##############################################################################
##
##  Decor application machinery core
##  2014-2017 (c) Vladi Belperchinov-Shabanski "Cade"
##  <cade@bis.bg> <cade@biscom.net> <cade@cpan.org>
##
##  LICENSE: GPLv2
##
##############################################################################
##
##  eXecType Message Server
##
##############################################################################
package Decor::Core::Net::Server::Worker;
use strict;
use Data::Dumper;
use Socket qw( IPPROTO_TCP TCP_NODELAY );

use Exception::Sink;
use Data::Tools;
use Data::Tools::Process;
use Data::Tools::Process::Sigs 1.65; #cc20261214 sig_ignore() before exit() in the idle alarm handler
use Net::Tools::Socket 1.60;
use Net::Tools::Socket::Protocols 1.60;
use Net::Tools::Socket::Err 1.60;
use Net::Waiter::Worker 2.21; #cc20261214 this class is now Net::Waiter 2.x worker, not the server

use Decor::Core::DSN;
use Decor::Core::Log;
use Decor::Core::Subs::Env;
use Decor::Shared::Utils; # de_create_random_id() # cc20261110-1

#-use parent qw( Net::Waiter ); #cc20261214
#cc20261214 Net::Waiter 2.x: the server (Net::Waiter) only listens and forks,
#cc20261214 connections are handled by its WORKER class, which is this one
#cc20261214 (and subclasses: App etc.), see decor-core-app-server.pl
use parent qw( Net::Waiter::Worker );

my $SOCKET_TIMEOUT = 60;
my $SERVER_IDLE_EXIT_ALARM     =  5*60; # seconds
my $SERVER_IDLE_EXIT_ALARM_MIN =  1*60; # seconds
my $SERVER_IDLE_EXIT_ALARM_MAX = 15*60; # seconds

#cc20261217 worker pid file and its owner pid, set by on_start(), removed by
#cc20261217 on_exit() or by END below, when the worker exits without on_exit()
#cc20261217 (idle alarm exit(), die), only KILL leaves the file behind
my $WORKER_PID_FILE;
my $WORKER_PID_OWNER;

sub on_start
{
  my $self = shift;
  de_set_log_prefix( "Decor::Core::Net::Server::Worker" );
}

sub break_main_loop
{
  my $self = shift;

  de_log_debug( "breaking main loop..." );
  $self->SUPER::break_main_loop();
}

sub on_accept_ok
{
  my $self = shift;
  my $sock = shift;
  binmode( $sock );
  # messages are written as length + data, without TCP_NODELAY Nagle and the
  # delayed ACK stall every message for ~40ms
  setsockopt( $sock, IPPROTO_TCP, TCP_NODELAY, 1 );
  my $peerhost = $sock->peerhost();
  my $peerport = $sock->peerport();
  de_log( "status: client connected from $peerhost:$peerport" );
#cc20261214 peer certificate moved to on_process(): Net::Waiter 2.x calls
#cc20261214 on_accept_ok() before the SSL handshake, there is no certificate yet
#-  if( $self->ssl_in_use() )
#-    {
#-    my $cn = $self->get_client_socket()->peer_certificate( 'cn' );
#-    de_log_debug( "peer certificate COMMON NAME [$cn]\n" );
#-    }
}

#cc20261214 Net::Waiter 2.x reports SSL handshake errors and timeouts here
sub on_ssl_error
{
  my $self = shift;
  my $err  = shift;

  de_log( "error: SSL handshake failed: $err" );
}

#cc20261214 Net::Waiter 2.x PREFORK mode: accept errors are reported by the worker
sub on_accept_error
{
  my $self = shift;
  my $err  = shift;

  de_log( "error: accept failed: $err" );
}

#cc20261214 Net::Waiter::Worker messages go to the Decor log, not STDERR
sub log
{
  my $self = shift;

  de_log( $_ ) for @_;
}

#cc20261214 Net::Waiter::Worker debug messages go to the Decor debug log
sub log_debug
{
  my $self = shift;

  de_log_debug( $_ ) for @_;
}

sub on_process_xt_message
{
  my $mi = shift;
  my $mo = shift;

  boom "on_process_xt_message() must be reimplemented in current class";
  return undef;
}

sub on_process_begin_reset
{
  my $self = shift;
  my $socket = shift;

  boom "on_process_begin_reset() must be reimplemented in current class";
  return undef;
}

sub on_process
{
  my $self   = shift;
  my $socket = shift;

  # TODO: re/init app name and root
  de_log_debug( "client connected, begin reset & starting main loop..." );

  #cc20261214 moved from on_accept_ok(), the SSL handshake is done now
  if( $self->ssl_in_use() )
    {
    my $cn = $socket->peer_certificate( 'cn' );
    de_log_debug( "peer certificate COMMON NAME [$cn]\n" );
    }

  #cc20261214 preforked workers serve many connections: clear state which a
  #cc20261214 previous connection may have left (no logout, manual transaction)
  subs_disable_manual_transaction();
  de_set_log_session( undef );

  $self->on_process_begin_reset( $socket );

  my $mc =  0; # message counter
  my $mi;      # input message. it is either hash reference or binary data scalar
  my $mo = {}; # output message
  while(4)
    {
#-    if( $self->{ 'BREAK_MAIN_LOOP' } )
    #cc20261214 Net::Waiter 2.x signal handlers only count signals, check_signals()
    #cc20261214 runs HUP/USR callbacks and break_main_loop() for INT/TERM
    if( $self->check_signals() )
      {
      de_log_debug( "exiting main loop..." );
      last;
      }
    server_idle_begin();

    my $ptype;
    ( $mi, $ptype ) = socket_protocol_read_message( $socket );

    if( ! defined $mi )
      {
      if( $SOCK_ERR == SOCK_E_EOF )
        {
        de_log_debug( "debug: end of communication channel" );
        }
      else
        {
        de_log( "error: cannot read incoming XTYPE message: $SOCK_ERRSTR" );
        }
      return 1;
      }

    $mi = { 'XT_BINDATA' => $mi } if $ptype eq 'b';

    $mo = {};
    $mc++;
    server_idle_end();
    de_log_debug2( "received message with PTYPE [$ptype]" );

    if( ! $mi or ref( $mi ) ne 'HASH' )
      {
      de_log( "error: invalid or empty XTYPE incoming message received" );
      return 2;
      #$self->break_main_loop();
      #next;
      }

    my $xt = uc $mi->{ 'XT' };
    de_log_dumper2( "MIMI" x 16, $mi );

    # TODO: check incoming message

    my $xt_utime = time();
    my $xt_ref_str  = "$$|$xt|$mc|$xt_utime";
    my $xt_ref_hash = lc md5_hex( $xt_ref_str );

    $mi->{ 'XT_UTIME' } = $xt_utime;
    $mi->{ 'XT_MC'    } = $mc;
    $mi->{ 'XT_REFH'  } = $xt_ref_hash;

    eval
      {
      $self->on_process_xt_message( $mi, $mo, $socket );
      # de_log_dumper2( "HANDLER MO RES " x 8, "$mo", $mo );
      };
    if( $@ )
      {
      my $ev = "$@";
      $ev =~ s/^BOOM: +\[\d+\] +//;
      $mo->{ 'XS' } = $ev =~ /^(E_[A-Z_0-9]+)(:\s*(.*?))?/ ? $ev : "E_INTERNAL: exception [$ev]";
      subs_disable_manual_transaction();
      eval { dsn_rollback(); }; # FIXME: eval/break-main-loop
      if( $@ )
        {
        de_log( "error: DSN ROLLBACK exception [$@]" );
        return undef; # exit process, force respawn and DB reconnect
        }
      }
    elsif( ! subs_in_manual_transaction() )
      {
      eval { dsn_commit(); };
      if( $@ )
        {
        de_log( "error: DSN COMMIT exception [$@]" );
        return undef; # exit process, force respawn and DB reconnect
        }
      }

    my $xs = $mo->{ 'XS' };

    if ( $xs =~ /^(OK|E_[A-Z_0-9]+)(:\s*(.*?))?/ )
      {
      $mo->{ 'XS'     } = uc $1;
      # $mo->{ 'XS_MSG' } =    $3; # error details message will not be reported back to client!
      }
    else
      {
      #de_log( "error: invalid or empty XTYPE STATUS (XS) [$xs], ignoring message" );
      # TODO: rollback?
      $mo = {};
      de_log( "error: unexpected or missing XSTATUS, got [$xs]" );
      $mo->{ 'XS' } = "E_STATUS";
      }

    if( $xs ne 'OK' )
      {
#-      my $err_ref = create_random_id( 4, 'ABCDEFGHJKLMNPQRTVWXY0123456789' ) . '-' . create_random_id( 4, 'ABCDEFGHJKLMNPQRTVWXY0123456789' ); # print read safe # cc20261110-1
      my $err_ref = de_create_random_id( 4, 'ABCDEFGHJKLMNPQRTVWXY0123456789' ) . '-' . de_create_random_id( 4, 'ABCDEFGHJKLMNPQRTVWXY0123456789' ); # print read safe # cc20261110-1
      $mo->{ 'XS_REF' } = $err_ref;
      de_log( "error: XTYPE [$xt] XSTATUS [$xs] XREF [$err_ref]" );
      de_log( "error: DBI::errstr [$DBI::errstr]" ) if DBI::errstr;
      }
    else
      {
      de_log_debug2( "debug: XTYPE [$xt] XSTATUS [$xs]" );
      }

    de_log_dumper2( "MOMO" x 16, $mo );
    my $send_file_name = $mo->{ '___SEND_FILE_NAME' };
    my $send_file_size = $mo->{ '___SEND_FILE_SIZE' };
    delete $mo->{ '___SEND_FILE_NAME' };
    delete $mo->{ '___SEND_FILE_SIZE' };
    $mo->{ '___FILE_SIZE' } = $send_file_size if $send_file_size > 0;

    my $mo_res = socket_protocol_write_message( $socket, $ptype, $mo );

    if( ! $mo_res )
      {
      de_log( "error: error sending outgoing XTYPE message: $SOCK_ERRSTR, breaking main loop..." );
      return 4;
      #$self->break_main_loop();
      #next;
      }

    if( $send_file_name and $send_file_size > 0 )
      {
      open( my $fi, '<', $send_file_name );
      binmode( $fi );

      my $read_size = 0;
      my $buf_size = 1024*1024;
      my $read;
      while(4)
        {
        my $data;
        $read = read( $fi, $data, $buf_size );
        $read_size += $read;
        my $write = socket_write( $socket, $data, $read );
        last if $read < $buf_size;
        }
      close( $fi );
      # TODO: check if read_size == send file size, boom and disconnect on error
      }
    }
  de_log_debug( "main loop did exit\n" );

  return 100;
}

#-----------------------------------------------------------------------------

sub server_idle_exit_handler
{
  de_log( "status: server idle exit alarm triggered [$SERVER_IDLE_EXIT_ALARM] sec, breaking main loop" );
  sig_ignore( 'SIGSET_CTRL' ); #cc20261214 Net::Waiter 2.x: protect END blocks from TERM sent by the server on stop
  exit;
}

sub server_idle_alarm_set
{
  my $idle_alarm_seconds = shift;
  if( $idle_alarm_seconds > 0 )
    {
    # idle alarm cap
    $idle_alarm_seconds = $SERVER_IDLE_EXIT_ALARM_MAX if $idle_alarm_seconds > $SERVER_IDLE_EXIT_ALARM_MAX;
    $idle_alarm_seconds = $SERVER_IDLE_EXIT_ALARM_MIN if $idle_alarm_seconds < $SERVER_IDLE_EXIT_ALARM_MIN;
    }
  else
    {
    $idle_alarm_seconds = 0;
    }
  $SERVER_IDLE_EXIT_ALARM = $idle_alarm_seconds;
  de_log_debug( "debug: idle alarm time advised to [$SERVER_IDLE_EXIT_ALARM] seconds" );
}

sub server_idle_begin
{
  return unless $SERVER_IDLE_EXIT_ALARM > 0;
  $SIG{ 'ALRM' } = \&server_idle_exit_handler;
  alarm( $SERVER_IDLE_EXIT_ALARM );
}

sub server_idle_end
{
  return unless $SERVER_IDLE_EXIT_ALARM > 0;
  alarm( 0 );
}

#-----------------------------------------------------------------------------

#-sub on_child_start #cc20261214 renamed to on_start() in Net::Waiter::Worker 2.x
sub on_start
{
  my $self = shift;

  my $pid_root = $self->{ 'OPT' }{ 'PID_ROOT' } or return undef;

  #-pidfile_create( "$pid_root.d/$$" );
  #cc20261217 plain file: the name is unique per pid, only this process writes it,
  #cc20261217 pidfile_create() locking is not needed and leaves a .lock file per pid
  dir_path_ensure( "$pid_root.d" );
  file_save( "$pid_root.d/$$", $$ );
  $WORKER_PID_FILE  = "$pid_root.d/$$"; #cc20261217
  $WORKER_PID_OWNER = $$;               #cc20261217
}

#-sub on_child_exit #cc20261214 renamed to on_exit() in Net::Waiter::Worker 2.x
sub on_exit
{
  my $self = shift;

  my $pid_root = $self->{ 'OPT' }{ 'PID_ROOT' } or return undef;

  #-pidfile_remove( "$pid_root.d/$$" ) if $pid_root;
  pidfile_remove( "$pid_root.d/$$" ); #cc20261218 $pid_root is checked above
  $WORKER_PID_FILE = undef; #cc20261217 removed, END has nothing to do
}

#cc20261217 exit() without on_exit(): idle alarm handler, die in the worker
#cc20261217 (fork pool exits with 255). owner check: processes forked by the
#cc20261217 worker (app code) must not remove its pid file
END
{
  unlink( $WORKER_PID_FILE ) if $WORKER_PID_FILE and $WORKER_PID_OWNER == $$;
}



### EOF ######################################################################
1;
