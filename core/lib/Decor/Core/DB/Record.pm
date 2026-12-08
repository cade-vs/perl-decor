##############################################################################
##
##  Decor application machinery core
##  2014-2017 (c) Vladi Belperchinov-Shabanski "Cade"
##  <cade@bis.bg> <cade@biscom.net> <cade@cpan.org>
##
##  LICENSE: GPLv2
##
##############################################################################
package Decor::Core::DB::Record;
use strict;

use parent 'Decor::Core::DB';
use Encode;
use Exception::Sink;
use Data::Tools 1.22;
use MIME::Base64;

use Decor::Shared::Types;
use Decor::Shared::Utils;
use Decor::Core::DSN;
use Decor::Shared::Describe;
use Decor::Core::Log;
use Decor::Core::DB::IO;
use Decor::Core::Code;
use Decor::Core::Form;
use Decor::Core::Subs::Env;

##############################################################################

# TODO: add profiles check and support
# TODO: add resolve checks for inter cross-DSN links
# TODO: add resolve READONLY/WRITE support for read/write
# TODO: check profile/taint mode logic, taint or get-profile should be first?

##############################################################################

sub __init
{
  my $self = shift;

  $self->{ 'DB::IO' } = new Decor::Core::DB::IO;
  $self->reset();

  1;
}

sub __reshape
{
  my $self   = shift;
  my $table  = shift;

  my $tdes   = des_describe( $table );
  my $ttype  = des_table_type( $tdes );

  my $reshape_class_name = "Decor::Core::DB::Record";
  if( $ttype ne 'GENERIC' )
    {
    my $ttype = uc( substr( $ttype, 0, 1 ) ) . lc( substr( $ttype, 1 ) );
    $reshape_class_name = "Decor::Core::DB::Record::$ttype";
    }

  return 0 if ref( $self ) eq $reshape_class_name;

  de_log_debug2( "debug: Decor::Core::DB::Record: $self reshaped as '$reshape_class_name'" );
  my $reshape_file_name = perl_package_to_file( $reshape_class_name );
  require $reshape_file_name;
  bless $self, $reshape_class_name;

  1;
}

sub reset
{
  my $self = shift;

  delete $self->{ 'BASE_TABLE'         };
  delete $self->{ 'BASE_ID'            };
  delete $self->{ 'RECORD_DATA'        };
  delete $self->{ 'RECORD_DATA_DB'     };
  delete $self->{ 'RECORD_MODIFIED'    };
  delete $self->{ 'RECORD_INSERT'      };
  delete $self->{ 'RECORD_IMODS'       };
  delete $self->{ 'RECORD_DATA_UPDATE' };

  return 1;
}

sub set_read_only
{
  my $self = shift;

  my $state = shift;

  # once set read-only, record cannot be brought back to read-write state
  $state = ( $self->{ 'READ_ONLY' } || 1 ) if $state < 1;

  $self->{ 'READ_ONLY' } = $state;

  return $state;
}

sub is_read_only
{
  my $self = shift;

  return $self->{ 'READ_ONLY' };
}

sub is_empty
{
  my $self = shift;

  return 0 if exists $self->{ 'BASE_TABLE' } and exists $self->{ 'RECORD_DATA' };
  return 1;
}

sub set_profile
{
  my $self  = shift;

  $self->SUPER::set_profile( @_ );
  $self->{ 'DB::IO' }->set_profile( @_ ); # sync taint mode

  return 1;
}

sub set_profile_locked
{
  my $self  = shift;

  $self->SUPER::set_profile_locked( @_ );
  $self->{ 'DB::IO' }->set_profile_locked( @_ ); # sync taint mode

  return 1;
}

sub taint_mode_on
{
  my $self  = shift;

  $self->SUPER::taint_mode_on( @_ );
  $self->{ 'DB::IO' }->taint_mode_on( @_ ); # sync taint mode

  return 1;
}

sub taint_mode_off
{
  my $self  = shift;

  $self->SUPER::taint_mode_off( @_ );
  $self->{ 'DB::IO' }->taint_mode_off( @_ ); # sync taint mode

  return 1;
}

sub create
{
  my $self  = shift;

  my $table = uc shift;
  my $id    =    shift;

  boom "invalid TABLE name [$table] or does not exist" unless des_exists( $table );
  boom "invalid ID [$id]"                              unless $id eq '' or de_check_id( $id );

  $self->check_if_locked_to( $table );

  # read-only records cannot create read-write objects
  my $ro = $self->is_read_only();

  $self->reset();

  $self->set_read_only( $ro ) if $ro > 0;

  $self->{ 'BASE_TABLE' } = $table;

  my $new_id = $self->__create_empty_data( $table, $id );

  $self->{ 'BASE_ID'    } = $new_id;

  $self->__reshape( $table );

  return $new_id;
}

sub create_read_only
{
  my $self  = shift;

  my $table = uc shift;
  my $id    =    shift;

  $self->set_read_only();
  return $self->create( $table, $id );
}

sub load
{
  my $self  = shift;

  my $table = uc shift;
  my $id    = shift;
  my $opt   = shift || {};

  boom "invalid TABLE name [$table] or does not exist" unless des_exists( $table );
  de_check_id_boom( $id, "invalid ID [$id]" );
  # TODO: check if opt is hashref

  $self->check_if_locked_to( $table, $id );

  $self->reset();

  # FIXME: try to load record first
  my %data = map { $_ => '' } @{ des_fields_list( $table ) };

  my $dbio = $self->{ 'DB::IO' };

  # $dbio is already taint-ed, so will not read restricted record
  my $data = $dbio->read_first1_by_id_hashref( $table, $id, { LOCK => $opt->{ 'LOCK' } } );

  if( ! $data )
    {
    # FIXME: need more here?
    return undef;
    }

  $self->{ 'BASE_TABLE' } = $table;
  $self->{ 'BASE_ID'    } = $id;

  $self->{ 'RECORD_DATA'    }{ $table }{ $id } = $data;
  $self->{ 'RECORD_DATA_DB' }{ $table }{ $id } = { %$data }; # copy, used for profile checks

  $self->__reshape( $table );

  return $id;
}

sub lock_to_table
{
  my $self  = shift;

  boom "cannot lock-to-table empty record (missing table name)" unless $self->{ 'BASE_TABLE' };

  $self->{ 'LOCKED_TO_TABLE' } = $self->{ 'BASE_TABLE' };
  1;
}

sub lock_to_record
{
  my $self  = shift;

  boom "cannot lock-to-record empty record (missing table name)" unless $self->{ 'BASE_TABLE' };
  boom "cannot lock-to-record record without id"                 unless $self->{ 'BASE_ID'    };

  $self->{ 'LOCKED_TO_TABLE' } = $self->{ 'BASE_TABLE' };
  $self->{ 'LOCKED_TO_ID'    } = $self->{ 'BASE_ID'    };
  1;
}

sub check_if_locked_to
{
  my $self  = shift;

  my $table = uc shift;
  my $id    = shift;

  my $locked_to_table = $self->{ 'LOCKED_TO_TABLE' };
  my $locked_to_id    = $self->{ 'LOCKED_TO_ID'    };

  return 1 unless $locked_to_table;

  boom "record is locked to table [$locked_to_table] and cannot be changed to [$table]" unless $locked_to_table eq $table;

  return 1 if $id eq '';
  return 1 unless $locked_to_id ne '';

  boom "record is locked to table:id [$locked_to_table:$locked_to_id] and cannot be changed to [$table:$id]" unless $locked_to_id > 0 and $locked_to_id == $id;

  1;
}

sub id
{
  my $self = shift;

  return ( exists $self->{ 'BASE_ID'    } and $self->{ 'BASE_ID'    } ) ? $self->{ 'BASE_ID'    } : undef;
}

sub table
{
  my $self = shift;

  return ( exists $self->{ 'BASE_TABLE' } and $self->{ 'BASE_TABLE' } ) ? $self->{ 'BASE_TABLE' } : undef;
}

#-----------------------------------------------------------------------------

sub __get_new_id
{
  my $self = shift;

  my $table = $self->table();
  boom "cannot get new ID for record without attached TABLE" unless $table;

  if( $self->is_read_only() )
    {
    return - ( 100 + $self->{ 'READ_ONLY_ID_COUNTER' }++ );
    }
  else
    {
    my $dbio = $self->{ 'DB::IO' };
    return $dbio->get_next_table_id( $table );
    }
}

sub __create_empty_data
{
  my $self = shift;

  my $table  = shift;
  my $new_id = shift;

####  my $dbio = $self->{ 'DB::IO' };

  if( ! $self->is_read_only() and $new_id <= 0 )
    {
###    $new_id = $dbio->get_next_table_id( $table );
    $new_id = $self->__get_new_id();
    }

  my $profile = $self->__get_profile();
  if( $profile and $self->taint_mode_get( 'TABLE' ) )
    {
    $profile->check_access_table_boom( 'INSERT', $table );
    }

  my %data; # FIXME: populate with defaults

  my $tdes = des_describe( $table );
  for my $field ( @{ des_fields_list( $tdes ) } )
    {
    my $fdes = des_fld( $tdes, $field );
    $data{ $field } = type_default( $fdes->{ 'TYPE' }{ 'NAME' } );
    }

  $data{ '_ID' } = $new_id;

  if( $profile and $self->taint_mode_get( 'ROWS' ) )
    {
    my $active_group = $profile->get_primary_group();
    for my $field ( @{ des_fields_list( $tdes ) } )
      {
      next unless $field =~ /^_(OWNER|READ|UPDATE|DELETE|LINK)(_|\z)/;
      $data{ $field } = $active_group;
      }
    }

  $self->{ 'RECORD_MODIFIED' }++;
  $self->{ 'RECORD_INSERT' }{ $table }{ $new_id }++;
  $self->{ 'RECORD_IMODS'  }{ $table }{ $new_id }++;
  $self->{ 'RECORD_DATA'   }{ $table }{ $new_id } = \%data;

  return $new_id;

}

# this module handles high-level, structured system/staged database io

sub get_fields_list
{
  my $self = shift;

  boom "record is empty, cannot be inspected: get_fields_list()" unless exists $self->{ 'BASE_TABLE' };

  my $base_table = $self->{ 'BASE_TABLE' };

  my $des = des_describe( $base_table );
  return des_fields_list( $des );
}

sub __read
{
  my $self = shift;

  boom "record is empty, cannot be read" if $self->is_empty();

  my $data_key = shift() ? 'RECORD_DATA_DB' : 'RECORD_DATA';

  my @res;
  my @fields = ( @_ == 1 and $_[0] eq '*' ) ? @{ $self->get_fields_list() } : @_;

  for my $field ( @fields )
    {
    $field =~ s/^-//;
    my ( $dst_table, $dst_field, $dst_id ) = $self->__resolve_field( $field );
    push @res, $dst_table ? $self->{ $data_key }{ $dst_table }{ $dst_id }{ $dst_field } : undef;
    }

  return wantarray ? @res : shift( @res );
}

sub __read_formatted
{
  my $self     = shift;
  my $data_key = shift;

  my $tdes = des_describe( $self->table() );

  my @res;
  my @fields = ( @_ == 1 and $_[0] eq '*' ) ? @{ $self->get_fields_list() } : @_;

  for my $field ( @fields )
    {
    $field =~ s/^-//; # allows: $value = read $record -NAME
    my $v    = $self->__read( $data_key, $field );
    my $type = $tdes->{ 'FIELD' }{ $field }{ 'TYPE' };
    my $vf   = type_format( $v, $type );
    push @res, $vf;
    }

  return wantarray ? @res : shift( @res );
}

*r   = *read;
*rdb = *read_db;
# reads current value of the record data
sub read
{
  my $self = shift;
  return $self->__read( 0, @_ );
}

sub read_formatted
{
  my $self = shift;

  return $self->__read_formatted( 0, @_ );
}

# reads original (database) value of the record data
sub read_db
{
  my $self = shift;
  return $self->__read( 1, @_ );
}

sub read_db_formatted
{
  my $self = shift;
  return $self->__read_formatted( 1, @_ );
}

sub read_all
{
  my $self = shift;

  return $self->read( @{ $self->get_fields_list() } );
}

sub read_all_db
{
  my $self = shift;

  return $self->read_db( @{ $self->get_fields_list() } );
}

sub __read_hash
{
  my $self = shift;

  boom "record is empty, cannot be read" if $self->is_empty();

  my $data_key = shift() ? 'RECORD_DATA_DB' : 'RECORD_DATA';

  my @res;
  my @fields = ( @_ == 1 and $_[0] eq '*' ) ? @{ $self->get_fields_list() } : @_;

  for my $field ( @fields )
    {
    my ( $dst_table, $dst_field, $dst_id ) = $self->__resolve_field( $field );

    push @res, $field;
    push @res, $dst_table ? $self->{ $data_key }{ $dst_table }{ $dst_id }{ $dst_field } : undef;
    }

  return wantarray ? @res : { @res };
}

sub read_hash
{
  my $self = shift;
  return $self->__read_hash( 0, @_ );
}

sub read_hash_db
{
  my $self = shift;
  return $self->__read_hash( 1, @_ );
}

sub read_hash_all
{
  my $self = shift;

  return $self->read_hash( @{ $self->get_fields_list() } );
}

sub read_hash_all_db
{
  my $self = shift;

  return $self->read_hash_db( @{ $self->get_fields_list() } );
}

*w = *write;
sub write
{
  my $self = shift;

  boom "record is empty, cannot be written"     if $self->is_empty();
  boom "record is read_only, cannot be written" if $self->is_read_only() > 1;

  my $profile = $self->__get_profile();

  my $mods_count = 0; # modifications count
  my @data = @_;
  while( @data )
    {
    my $field = shift( @data );
    my $value = shift( @data );

    $field =~ s/^-//; # allows: write $record -NAME => $value

    boom "cannot write reference value [$value] for field [$field]" if ref $value;

    my ( $dst_table, $dst_field, $dst_id, $dst_fdes ) = $self->__resolve_field( $field, { WRITE => 1 } );

#use Data::Dumper;
#print Dumper( '--------', $self );

    if( $profile and $self->taint_mode_get( 'FIELDS' ) )
      {
      my $oper = $self->{ 'RECORD_INSERT' }{ $dst_table }{ $dst_id } ? 'INSERT' : 'UPDATE';
#use Data::Dumper;
#print Dumper( '--------oper: ', $oper, $dst_table, $dst_field );
      $profile->check_access_table_field_boom( $oper, $dst_table, $dst_field );

      my $dst_fdes = des_fld( $dst_table, $dst_field );

      LINKCHECK: while( des_is_linked( $dst_fdes ) or des_is_widelinked( $dst_fdes ) )
        {
        my $linked_table;
        my $linked_id;

        if( des_is_linked( $dst_fdes ) )
          {
          $linked_table = $dst_fdes->{ 'LINKED_TABLE' };
          $linked_id    = $value;
          if( $linked_id == 0 )
            {
            # value is zero, which is ok, points the base record
            $value = 0;
            last LINKCHECK;
            }
          }
        else
          {
          # $dst_ftype_name eq 'WIDELINK'
          if( $value eq '' )
            {
            # value is empty, which is ok, does not point to any record
            last LINKCHECK;
            }
          ( $linked_table, $linked_id ) = type_widelink_parse( $value );
          if( $linked_table eq '' or $linked_id == 0 )
            {
            # value is zero, which is ok, points the base record
            $linked_id = 'x';
            last LINKCHECK;
            }
          }

# print STDERR "LINK-------------------------------CHECK--------------------- $dst_table, $dst_field, $dst_id => $linked_table:$field=$value\n";

        # TODO: should we check also TABLE access?
        my $check_io = new Decor::Core::DB::IO;
        $check_io->set_profile_locked( $profile );
        $check_io->taint_mode_on( 'ROWS' );
        last LINKCHECK if $check_io->read_field( $linked_table, '_ID', '_ID = ?', { BIND => [ $linked_id ], CHECK_ROW_ACCESS => [ 'READ', 'LINK' ] } );

        my $user = subs_get_current_user();
        my $sess = subs_get_current_session();

        my $user_id = $user->id();
        my $sess_id = $sess->id();

        my $reserved_io = new Decor::Core::DB::IO;
        last LINKCHECK if $reserved_io->read_field( 'DE_RESERVED_IDS', '_ID', 'USR = ? AND SESS = ? AND RESERVED_TABLE = ? AND RESERVED_ID = ? AND ACTIVE = ?', { BIND => [ $user_id, $sess_id, $linked_table, $linked_id, 1 ] } );

        my $table = $self->table();
        boom "E_ACCESS: Record::write(): LINK field [$table:$field=$value] points to a forbidden or invalid record [$dst_table:_ID:$value]";
        }
      }

    # FIXME: check for number values
    next if $self->{ 'RECORD_DATA' }{ $dst_table }{ $dst_id }{ $dst_field } eq $value;
    # FIXME: IMPORTANT: check for DB data read for update records!

    $mods_count++;

    # mark the record and specific fields as modified
    $self->{ 'RECORD_MODIFIED'    }++;
    $self->{ 'RECORD_IMODS'       }{ $dst_table }{ $dst_id }++;
    $self->{ 'RECORD_DATA'        }{ $dst_table }{ $dst_id }{ $dst_field } = $value;
    $self->{ 'RECORD_DATA_UPDATE' }{ $dst_table }{ $dst_id }{ $dst_field } = $value;
    }

  return $mods_count;
}

sub __resolve_field
{
  my $self = shift;

  my $field = uc shift;
  my $opt   = shift;

  my $base_table = $self->{ 'BASE_TABLE' };
  my $base_id    = $self->{ 'BASE_ID'    };

  my $write_resolve = $opt->{ 'WRITE' };

  if( $field !~ /\./ ) # if no path was given, i.e. field.field.field
    {
    boom "cannot resolve table/field [$base_table/$field]" unless des_exists( $base_table, $field );
    return ( $base_table, $field, $base_id );
    }

  my @fields = split /\./, $field;

  my $current_table = $base_table;
  my $current_field = shift @fields;
  my $current_id    = $base_id;
  while(4)
    {
#print "debug: record resolve table [$current_table] field [$current_field] id [$current_id] fields [@fields]\n";
    if( @fields == 0 )
      {
      boom "cannot resolve table/field [$current_table/$current_field]" unless des_exists( $current_table, $current_field );
      return ( $current_table, $current_field, $current_id );
      }
    my $field_des = des_fld( $current_table, $current_field );
    my $field_type_name = $field_des->{ 'TYPE' }{ 'NAME' };

    boom "cannot resolve table/field [$current_table/$current_field] it is not a link field" unless des_is_linked( $field_des );

    my $linked_table;
    my $next_id;
    if( $field_type_name eq 'LINK' )
      {
      $linked_table = $field_des->{ 'LINKED_TABLE' };
      $next_id      = $self->{ 'RECORD_DATA'  }{ $current_table }{ $current_id }{ $current_field };
      }
    elsif( $field_type_name eq 'WIDELINK' )
      {
      ( $linked_table, $next_id ) = type_widelink_parse( $self->{ 'RECORD_DATA'  }{ $current_table }{ $current_id }{ $current_field } );
      }
    else
      {
      boom "cannot resolve field, current position is NOT A LINK or WIDELINK [$current_table:$current_field] in field path [$field]";
      }

    boom "cannot resolve table/field [$current_table/$current_field] invalid linked table [$linked_table]" unless des_exists( $linked_table );

    if( $next_id == 0 )
      {
      return () unless $write_resolve;
      # __create_empty_data() will check for INSERT access
      # FIXME: TODO: check if ID already given inside the link field
      $next_id = $self->__create_empty_data( $linked_table );

      my $profile = $self->__get_profile();
      if( $profile )
        {
        my $current_insert = $self->{ 'RECORD_INSERT' }{ $current_table }{ $current_id };
        if( $self->taint_mode_get( 'FIELDS' ) )
          {
          my $oper = $current_insert ? 'INSERT' : 'UPDATE';
          $profile->check_access_table_field_boom( $oper, $current_table, $current_field );
          }
        if( $self->taint_mode_get( 'ROWS' ) )
          {
          # the row that gets the new link, from the db (pending writes cannot pass their own check), current data only for not yet inserted rows # cc20261109-5
          my $row_data = $current_insert ? $self->{ 'RECORD_DATA' }{ $current_table }{ $current_id } : $self->{ 'RECORD_DATA_DB' }{ $current_table }{ $current_id }; # cc20261109-5
          # check if owner(s) is ok
#-          $profile->check_access_row_boom( 'OWNER',  $current_table, $self ); # cc20261109-5
          $profile->check_access_row_boom( 'OWNER',  $current_table, $row_data ); # cc20261109-5
          # check for UPDATE access, but only for non-insert records
#-          $profile->check_access_row_boom( 'UPDATE', $current_table, $self ) unless $current_insert; # cc20261109-5
          $profile->check_access_row_boom( 'UPDATE', $current_table, $row_data ) unless $current_insert; # cc20261109-5
          }
        }

      $self->{ 'RECORD_IMODS'       }{ $current_table }{ $current_id }++;
      $self->{ 'RECORD_DATA'        }{ $current_table }{ $current_id }{ $current_field } = $next_id;
      $self->{ 'RECORD_DATA_UPDATE' }{ $current_table }{ $current_id }{ $current_field } = $next_id;

      $current_table = $linked_table;
      $current_id    = $next_id;
      $current_field = shift @fields;
      }
    else
      {
      if( ! exists $self->{ 'RECORD_DATA'  }{ $linked_table }{ $next_id } )
        {
        my $dbio = $self->{ 'DB::IO' };
        my $data = $dbio->read_first1_by_id_hashref( $linked_table, $next_id );

        boom "DB data error: $current_table:$current_id:$current_field points to non-existing record: $linked_table:$next_id" unless $data;

        #FIXME: loadin path records is not a modification, remove after test
        ###$self->{ 'RECORD_MODIFIED' }++;
        ###$self->{ 'RECORD_IMODS'    }{ $linked_table }{ $next_id }++;
        $self->{ 'RECORD_DATA'     }{ $linked_table }{ $next_id } = $data;
        $self->{ 'RECORD_DATA_DB'  }{ $linked_table }{ $next_id } = { %$data }; # copy, used for profile checks
        }
      $current_table = $linked_table;
      $current_id    = $next_id;
      $current_field = shift @fields;
      }
    }
}

sub save
{
  my $self = shift;

  return 1 if $self->is_read_only();

  return undef unless $self->{ 'RECORD_MODIFIED' } > 0;
  my $dbio = $self->{ 'DB::IO' };

  my $profile = $self->__get_profile();

  my @tables = keys( %{ $self->{ 'RECORD_DATA' } } );
  for my $table ( @tables )
    {
    my @ids = keys( %{ $self->{ 'RECORD_IMODS'  }{ $table } } );
    for my $id ( @ids )
      {
      next unless $self->{ 'RECORD_IMODS' }{ $table }{ $id };
      delete $self->{ 'RECORD_IMODS' }{ $table }{ $id };

      next if $id == 0; # skip base records

      if( $self->{ 'RECORD_INSERT' }{ $table }{ $id } )
        {
        if( $profile )
          {
          if( $self->taint_mode_get( 'TABLE' ) )
            {
            $profile->check_access_table_boom( 'INSERT', $table );
            }
          }

        my $data = $self->{ 'RECORD_DATA' }{ $table }{ $id };
        my $new_id = $dbio->insert( $table, $data );

        delete $self->{ 'RECORD_INSERT'      }{ $table }{ $id };
        delete $self->{ 'RECORD_DATA_UPDATE' }{ $table }{ $id };
        $self->{ 'RECORD_DATA_DB' }{ $table }{ $id } = { %$data }; # copy
        }
      else
        {
        if( $profile )
          {
          if( $self->taint_mode_get( 'TABLE' ) )
            {
            $profile->check_access_table_boom( 'UPDATE', $table );
            }

          if( $self->taint_mode_get( 'ROWS' ) )
            {
            # this row as loaded from the db, not the base record and not the pending writes (a written _OWNER cannot pass its own check) # cc20261109-5
            my $row_data_db = $self->{ 'RECORD_DATA_DB' }{ $table }{ $id }; # cc20261109-5
#-            $profile->check_access_row_boom( 'OWNER',  $table, $self ); # cc20261109-5
#-            $profile->check_access_row_boom( 'UPDATE', $table, $self ); # cc20261109-5
            $profile->check_access_row_boom( 'OWNER',  $table, $row_data_db ); # cc20261109-5
            $profile->check_access_row_boom( 'UPDATE', $table, $row_data_db ); # cc20261109-5
            }
          }

        my $data = $self->{ 'RECORD_DATA_UPDATE' }{ $table }{ $id };
        my $ok_id = $dbio->update_id( $table, $data, $id );
        delete $self->{ 'RECORD_DATA_UPDATE' }{ $table }{ $id };
        }
      }
    }
  $self->{ 'RECORD_MODIFIED' } = 0;

  return 1;
}

sub copy
{
  my $self = shift;

  boom "cannot copy fields with odd number of arguments" if @_ % 2;

  my %map  = @_;

  while( my ( $k, $v ) = each %map )
    {
    $self->write( $k, $self->read( $v ) );
    }
}

sub copy_from_rec
{
  my $self    = shift;

  my $src_rec = shift;

  $self->write( $src_rec->read_hash( @_ ) );
}

# syn: inc( $field1 => $inc_value1, 'field2' => 44, ... )
# ret: last modified field original value
# doc: increments record's fields' values with given numbers or with 1 if omitted
# exa: $rec->inc( 'SESSIONS' ); # increment by 1, returns old value
# exa: $rec->inc( 'USERS' => 3, 'OFFICES' ); # USERS+3, OFFICES+1, returns original OFFICES' value

sub inc
{
  my $self    = shift;

  my @data = shift;
  while( @data )
    {
    my $f = shift;
    my $v = shift || 1;

    my $vo = $self->read( $f );
    $self->write( $f, $vo + $v );

    return $vo unless @data;
    }

  return undef; # unreachable
}

# syn: inc( $field1 => $inc_value1, 'field2' => 44, ... )
# ret: last modified field original value
# doc: decrements record's fields' values with given numbers or with 1 if omitted
# ref: inc()

sub dec
{
  my $self    = shift;

  my @data = shift;
  while( @data )
    {
    my $f = shift;
    my $v = shift || 1;

    my $vo = $self->read( $f );
    $self->write( $f, $vo - $v );

    return $vo unless @data;
    }

  return undef; # unreachable
}


#-----------------------------------------------------------------------------

sub select
{
  my $self = shift;

  my $table = uc shift;
  my $where = shift;
  my $opt   = shift;

  boom "invalid TABLE name [$table] or does not exist" unless des_exists( $table );

  $self->reset();
  my $dbio = $self->{ 'SELECT::DB::IO' } = new Decor::Core::DB::IO;

  $self->__reshape( $table );

  $self->{ 'BASE_TABLE' } = $table;

  if( $self->__get_profile() )
    {
    $dbio->set_profile( $self->__get_profile() );
    ############ $dbio->taint_mode_on( $self->taint_mode_get_all_enabled() );
    # FIXME: this should only enable ROWS taint?
    $dbio->taint_mode_on( 'ROWS' ) if $self->taint_mode_get( 'ROWS' );
    }

  my $fields = des_fields_list( $table );
  return $dbio->select( $table, $fields, $where, $opt );
}

sub next
{
  my $self  = shift;

  my $dbio = $self->{ 'SELECT::DB::IO' };
  boom "cannot call next() before successful select()" unless $dbio;

  # TODO: add at least base_table, even no data found at all

  $self->reset();

  $self->{ 'SELECT::DB::IO' } = $dbio;
  my $table = $dbio->{ 'SELECT' }{ 'BASE_TABLE' };

  my $data = $dbio->fetch();

  return undef unless $data;

  my $id = $data->{ '_ID' };

  $self->check_if_locked_to( $table, $id );

  $self->{ 'BASE_TABLE' } = $table;
  $self->{ 'BASE_ID'    } = $id;

  $self->{ 'RECORD_DATA'    }{ $table }{ $id } = $data;
  $self->{ 'RECORD_DATA_DB' }{ $table }{ $id } = { %$data }; # copy, used for profile checks

  return $id;
}

sub finish
{
  my $self = shift;

  my $dbio = $self->{ 'SELECT::DB::IO' };

  $dbio->finish();

  delete $self->{ 'SELECT::DB::IO' };

  1;
}

sub select_first1
{
  my $self = shift;

  $self->select( @_ );
  my $res = $self->next();
  $self->finish();

  return defined $res ? $res : undef;
}

sub count
{
  my $self = shift;
  my $where = shift;
  my $opts  = shift;

  my $dbio  = $self->{ 'DB::IO' };
  my $table = $self->table();

  return $dbio->count( $table, $where, $opts );
}

#-----------------------------------------------------------------------------

sub delete
{
  my $self = shift;

  my $db_io = $self->{ 'DB::IO' };

  my $rc = $db_io->delete_id( $self->table(), $self->id() );

  $self->reset() if $rc;

  return $rc;
}

#-----------------------------------------------------------------------------

sub commit
{
  my $self = shift;

  dsn_commit();
}

sub savepoint
{
  my $self    = shift;
  my $sp_name = shift;

  my $des = des_describe( $self->table() );
  my $dsn = des_dsn_name( $des );
  dsn_savepoint( $sp_name, $dsn );
}

sub rollback
{
  my $self = shift;

  dsn_rollback();
}

sub rollback_to_savepoint
{
  my $self    = shift;
  my $sp_name = shift;

  my $des = des_describe( $self->table() );
  my $dsn = des_dsn_name( $des );
  dsn_rollback_to_savepoint( $sp_name, $dsn );
}

### HELPERS ##################################################################

sub select_backlinked_records
{
  my $self  = shift;
  my $field = shift;
  my $opts  = shift || {};

  my ( $dst_table, $dst_field, $dst_id ) = $self->__resolve_field( $field );

  my $fdes = des_fld( $dst_table, $dst_field );
  my $ftype_name = $fdes->{ 'TYPE' }{ 'NAME' };

  boom "cannot select backlinked records of [$field] it is not a BACKLINK field" unless $ftype_name eq 'BACKLINK';

  my ( $backlinked_table, $backlinked_field ) = des_backlink_details( $fdes );
  my $base_id = $self->id();

  my $srec = new Decor::Core::DB::Record;

  $srec->select( $backlinked_table, "$backlinked_field = ?", { BIND => [ $dst_id ], %$opts } );

  return $srec;
}

sub get_linked_record
{
  my $self  = shift;
  my $field = shift;

  my ( $dst_table, $dst_field, $dst_id ) = $self->__resolve_field( $field );

  my $fdes = des_fld( $dst_table, $dst_field );
  my $ftype_name = $fdes->{ 'TYPE' }{ 'NAME' };

  # TODO: support for WIDELINKs
  boom "cannot get linked record of [$field] it is not a LINK field" unless $ftype_name eq 'LINK';

  my ( $linked_table, $linked_field ) = des_link_details( $fdes );

  my $id;
  if( $field =~ /\./ )
    {
    # there is path
    my $prec = new Decor::Core::DB::Record;
    $prec->load( $dst_table, $dst_id ) or return undef;
    $id = $prec->read( $dst_field );
    }
  else
    {
    # no path, this is the same record (self)
    $id = $self->read( $field );
    }


  my $lrec = new Decor::Core::DB::Record;
  $lrec->load( $linked_table, $id ) or return undef;
  return $lrec;
}

sub count_backlinked_records
{
  my $self  = shift;
  my $field = shift;
  my $opts  = shift || {};

  my ( $dst_table, $dst_field, $dst_id ) = $self->__resolve_field( $field );

  my $fdes = des_fld( $dst_table, $dst_field );
  my $ftype_name = $fdes->{ 'TYPE' }{ 'NAME' };

  boom "cannot select backlinked records of [$field] it is not a BACKLINK field" unless $ftype_name eq 'BACKLINK';

  my ( $backlinked_table, $backlinked_field ) = des_backlink_details( $fdes );

  my $sio  = new Decor::Core::DB::IO;
  return $sio->count( $backlinked_table, "$backlinked_field = ?", { BIND => [ $dst_id ], %$opts } );
}

sub select_map_far_records
{
  my $self  = shift;
  my $field = shift;
  my $opts  = shift || {};

  my ( $dst_table, $dst_field, $dst_id ) = $self->__resolve_field( $field );

  my $fdes = des_fld( $dst_table, $dst_field );
  my $ftype_name = $fdes->{ 'TYPE' }{ 'NAME' };

  boom "cannot select map records of [$field] it is not a MAP field" unless $ftype_name eq 'MAP';

  my ( $map_table, $map_near_field, $map_far_field, $far_table, $far_field ) = des_map_details( $fdes );

  # FIXME: far far far from optimal!
  my $io = new Decor::Core::DB::IO;
  my $ids = $io->read_all_fields( $map_table, $map_far_field, "$map_near_field = ?", { BIND => [ $dst_id ] } );

  my $ipc = join( ',', ( '?' ) x @$ids );

  my $far_rec = new Decor::Core::DB::Record;
  if( @$ids > 0 )
    {
    $far_rec->select( $far_table, "_ID in ( $ipc )", { BIND => [ @$ids ] } ) or return undef;
    }

  return $far_rec;
}


### METHODS ##################################################################

sub method_exists
{
  my $self = shift;
  my $name = shift;

  return de_code_exists( 'tables', $self->table(), $name );
}

sub method
{
  my $self = shift;
  my $name = shift;

  boom "cannot execute methods on EMPTY record" if $self->is_empty();

  if( ! de_code_exists( 'tables', $self->table(), $name ) )
    {
    de_log_debug( "warning: method does not exist: ".$self->table()."::$name" );
    return undef;
    }

  return de_code_exec( 'tables', $self->table(), $name, $self, @_ );
}

### HELPERS ##################################################################


# TODO: allow F1.F2.F3...

sub exists
{
  my $self  = shift;
  my $field = shift;

  return des_exists( $self->table(), $field );
}

### CLIENT IO ################################################################

sub __client_io_enable
{
  my $self = shift;

  $self->{ 'CLIENT:IO:ENABLED' } = 1;
}

sub __client_io_disable
{
  my $self = shift;

  $self->{ 'CLIENT:IO:ENABLED' } = 0;
}

sub __check_client_io
{
  my $self = shift;

  boom "this record has CLIENT ID DISABLED so no api methods can be called" unless $self->{ 'CLIENT:IO:ENABLED' };
}

sub __check_edit_cache_sid
{
  my $self = shift;

  boom "this record does not have EDIT_CACHE_SID so cache data is disabled" unless $self->{ 'EDIT_CACHE_SID' };
}

#-----------------------------------------------------------------------------

sub method_reset_errors
{
  my $self = shift;

  $self->__check_client_io();
  delete $self->{ 'CLIENT:IO:METHOD:ERRORS' };
}

sub method_add_error
{
  my $self = shift;

  $self->__check_client_io();
  push @{ $self->{ 'CLIENT:IO:METHOD:ERRORS' }{ '*' } }, @_;
  $self->{ 'CLIENT:IO:METHOD:ERRORS' }{ '#' } += @_;
}

sub method_add_field_error
{
  my $self = shift;
  my $name = uc shift;

  $self->__check_client_io();
  push @{ $self->{ 'CLIENT:IO:METHOD:ERRORS' }{ $name } }, @_;
  $self->{ 'CLIENT:IO:METHOD:ERRORS' }{ '#' } += @_;
}

sub method_get_errors_hashref
{
  my $self = shift;

  $self->__check_client_io();
  return $self->{ 'CLIENT:IO:METHOD:ERRORS' };
}

sub method_get_errors_count
{
  my $self = shift;

  $self->__check_client_io();
  return $self->{ 'CLIENT:IO:METHOD:ERRORS' }{ '#' };
}

#-----------------------------------------------------------------------------

our %MIME_TYPES = (
                  HTML => 'text/html',
                  TEXT => 'text/plain',
                  CSV  => 'text/csv',
                  JPG  => 'image/jpeg',
                  JPEG => 'image/jpeg',
                  GIF  => 'image/gif',
                  PNG  => 'image/png',
                  BIN  => 'application/octet-stream',
                  PDF  => 'application/pdf',
                  TAR  => 'application/x-tar',
                  ZIP  => 'application/zip',
                  XML  => 'application/xml',
                  JSON => 'application/json',
                  );

sub return_file_text
{
  my $self = shift;
  my $text = shift;
  my $type = uc shift || 'TEXT';

  $self->__check_client_io();
  $self->{ 'CLIENT:IO:FILE:BODY' } = $text;
  $self->{ 'CLIENT:IO:FILE:MIME' } = $MIME_TYPES{ $type } || $type;
}

sub get_return_file_body_mime
{
  my $self = shift;

  $self->__check_client_io();
  return ( $self->{ 'CLIENT:IO:FILE:BODY' }, $self->{ 'CLIENT:IO:FILE:MIME' } );
}

sub inject_return_file_into_mo
{
  my $self = shift;
  my $mo   = shift;

  return unless $self->{ 'CLIENT:IO:FILE:BODY' } ne '' and $self->{ 'CLIENT:IO:FILE:MIME' };

  $mo->{ 'RETURN_FILE_BODY' } = encode_base64( Encode::is_utf8( $self->{ 'CLIENT:IO:FILE:BODY' } ) ? Encode::encode_utf8( $self->{ 'CLIENT:IO:FILE:BODY' } ) : $self->{ 'CLIENT:IO:FILE:BODY' } );
  $mo->{ 'RETURN_FILE_MIME' } =                $self->{ 'CLIENT:IO:FILE:MIME' };
  $mo->{ 'RETURN_FILE_XENC' } = 'BASE64';
}

#-----------------------------------------------------------------------------

sub form_gen_data
{
  my $self      = shift;

  my $form_name = shift;
  my $data      = shift;
  my $opts      = shift;

  return de_form_gen_rec_data( $form_name, $self, $data, $opts );
}

#-----------------------------------------------------------------------------

sub __edit_cache_set_key
{
  my $self      = shift;

  my $ec_sid = shift;

  # FIXME: encode base64 if non-printable?
  $self->{ 'EDIT_CACHE_SID' } = $ec_sid;
}

sub edit_cache_get
{
  my $self      = shift;

  $self->__check_edit_cache_sid();
  $self->{ 'EDIT_CACHE_SID:MODIFIED' }++;

  my $ec_sid = $self->{ 'EDIT_CACHE_SID'      };

  my $dbio  = $self->{ 'DB::IO' };

  my $chr;
  my $hr = $dbio->read_first1_hashref( 'DE_EDIT_CACHE', 'CACHE_KEY = ?', { BIND => [ $ec_sid ], LOCK => 1 } );
  if( $hr )
    {
    $chr = ref_thaw( $hr->{ 'CACHE_DATA' } );
    }
  else
    {
    $chr = {};
    }
  $self->{ 'EDIT_CACHE_SID:DATA' } = $chr;

  return $chr;
}

sub edit_cache_save
{
  my $self      = shift;

#- already checked in check_edit_cache_sid  return undef unless $self->{ 'EDIT_CACHE_SID' };
  # TODO: REVIEW: this early return is NOT a duplicate of __check_edit_cache_sid(),
  # it was added by 36875b6 (2019, fixed-cache-less-update-s) and commented out
  # by a2970e8 (2026-11-10) as "already checked". sub_update() and others call
  # edit_cache_save() always, but EDIT_CACHE_SID is set only if the client sent
  # EDIT_SID (__sub_attach_edit_cache_sid_to_rec()), so every update without an
  # edit session boomed. no edit session means nothing to save, not an error.
  # edit_cache_get() still booms, reading the cache without a session is an error.
  # review: should callers check for EDIT_CACHE_SID instead, or keep it here?
  #
  # 20261124-005832.345 <0.007> App.pm[22804]{10568} error: XTYPE [U] XSTATUS [E_INTERNAL: exception [this record does not have EDIT_CACHE_SID so cache data is disabled
  #       [22804] 1: Exception::Sink::boom                                 /home/cade/pro/decor//core/lib/Decor/Core/DB/Record.pm line 1204
  #       [22804] 2: Decor::Core::DB::Record::__check_edit_cache_sid       /home/cade/pro/decor//core/lib/Decor/Core/DB/Record.pm line 1357
  #       [22804] 3: Decor::Core::DB::Record::edit_cache_save              /home/cade/pro/decor//core/lib/Decor/Core/Subs.pm line 1439
  #       [22804] 4: Decor::Core::Subs::sub_update                         /home/cade/pro/decor//core/lib/Decor/Core/Subs.pm line 179
  #       [22804] 5: Decor::Core::Subs::subs_process_xt_message            /home/cade/pro/decor//core/lib/Decor/Core/Net/Server/App.pm line 25
  #       [22804] 6: Decor::Core::Net::Server::App::on_process_xt_message  /home/cade/pro/decor//core/lib/Decor/Core/Net/Server.pm line 149
  #       [22804] 7: (eval)                                                /home/cade/pro/decor//core/lib/Decor/Core/Net/Server.pm line 148
  #       [22804] 8: Decor::Core::Net::Server::on_process                  /usr/local/share/perl/5.40.1/Net/Waiter.pm line 427
  #       [22804] 9: Net::Waiter::__run_preforked_child                    /usr/local/share/perl/5.40.1/Net/Waiter.pm line 385
  #       [22804] 10: Net::Waiter::__run_prefork                            /usr/local/share/perl/5.40.1/Net/Waiter.pm line 150
  #       [22804] 11: Net::Waiter::run                                      /usr/local/decor/core/bin/decor-core-app-server.pl line 315
  # ]] XREF [FJ76-TL0K]
  return undef unless $self->{ 'EDIT_CACHE_SID' };
  $self->__check_edit_cache_sid();
  return unless $self->{ 'EDIT_CACHE_SID:MODIFIED' } > 0;
  $self->{ 'EDIT_CACHE_SID:MODIFIED' } = 0;

  my $ec_sid = $self->{ 'EDIT_CACHE_SID'      };
  my $ec_fdt = $self->{ 'EDIT_CACHE_SID:DATA' };

  my $dbio  = $self->{ 'DB::IO' };

  my $res = $dbio->update( 'DE_EDIT_CACHE', { 'CACHE_DATA' => ref_freeze( $ec_fdt ), MTIME => time() }, 'CACHE_KEY = ?', { BIND => [ $ec_sid ] } );
  if( $res < 1 )
    {
    $res = $dbio->insert( 'DE_EDIT_CACHE', { 'CACHE_KEY' => $ec_sid, 'CACHE_DATA' => ref_freeze( $ec_fdt ), CTIME => time() },  );
    }

  return $res;
}

#-----------------------------------------------------------------------------

sub write_widelink
{
  my $self  = shift;

  my $field  = shift;
  my $table  = shift;
  my $id     = shift;
  my $lfield = shift;

  my $data = type_widelink_construct( TABLE => $table, ID => $id, FIELD => $lfield );

  # if $data is constructed then all are checked, check for existing table
  boom "rec::write_widelink: TABLE [$table] does not exist" unless des_exists( $table );

  return $self->write( $field => $data );
}

sub read_widelink
{
  my $self  = shift;

  my $field  = shift;
  return type_widelink_parse( $self->read( $field ) );
}

### EOF ######################################################################
1;
