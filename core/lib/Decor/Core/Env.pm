##############################################################################
##
##  DECOR application machinery core
##  2014-2026 (c) Vladi Belperchinov-Shabanski "Cade"
##  <cade@bis.bg> <cade@biscom.net> <cade@cpan.org>
##
##  LICENSE: GPLv2
##
##############################################################################
##
##  environment settings store, no logic here
##
##  all settings are set once by Decor::Core::Boot via set_env() and then
##  locked by lock_env(), the rest of the code reads them with de_* getters,
##  getters boom on missing settings (i.e. de_boot() was not called)
##
##  @INC is outside decor code space and may be extended at runtime with
##  de_inc_add()
##
##############################################################################
package Decor::Core::Env;
use strict;

use Exporter;
BEGIN
{
our @ISA    = qw( Exporter );
#cc20261215 export de_env_init_done (was de_init_done, the sub was renamed)
our @EXPORT = qw(

                de_env
                de_env_exists
                de_env_init_done

                de_root
                de_app_name
                de_app_dir
                de_app_cfg
                de_log_dir
                de_bundles
                de_bundles_dirs

                de_version

                de_inc_add
                de_inc_list

                );
}

use Exception::Sink;
use Data::Lock qw( dlock ); #cc20261215 de_env_setup() locks %ENV_SETTINGS

##############################################################################

my $VERSION = '1.01';

my %ENV_KEYS = map { $_ => 1 } qw(
                                   ROOT
                                   APP_NAME
                                   APP_DIR
                                   LOG_DIR
                                   APP_CFG
                                   BUNDLES
                                   BUNDLES_DIRS
                                   LIB_DIRS
                                   ETC_DIRS
                                 );

my %ENV_SETTINGS;
my $ENV_LOCKED;

### SETTINGS, NOT EXPORTED, ONLY FOR Decor::Core::Boot #######################

sub de_env_setup
{
  my $settings = shift;

  boom "environment is already initialized" if $ENV_LOCKED;
  boom "invalid environment settings, expected HASH ref" unless ref( $settings ) eq 'HASH';

  my %new = map { uc( $_ ) => $settings->{ $_ } } keys %$settings;

  boom "duplicate environment setting names (case)" unless keys %new == keys %$settings;
  for my $name ( sort keys %new )
    {
    boom "unknown environment setting name [$name]" unless exists $ENV_KEYS{ $name };
    }
  for my $name ( sort keys %ENV_KEYS )
    {
    boom "missing environment setting [$name]" unless exists $new{ $name };
    }

  %ENV_SETTINGS = %new;
  dlock \%ENV_SETTINGS;
  $ENV_LOCKED = 1;

  return 1;
}


### GETTERS ##################################################################

# de_env( 'NAME' ) returns setting value, booms if it is not set
#cc20261215 booms unless de_env_setup() is done (any name), de_env_setup()
#cc20261215 requires all names, so after it every known name is set
sub de_env
{
  my $name = uc shift;

  boom "environment is not set up, cannot get [$name], call de_boot() first" unless $ENV_LOCKED;
  boom "unknown environment setting name [$name]" unless exists $ENV_KEYS{ $name };
  return $ENV_SETTINGS{ $name };
}

sub de_env_exists
{
  my $name = uc shift;

  boom "unknown environment setting name [$name]" unless exists $ENV_KEYS{ $name };
  return exists $ENV_SETTINGS{ $name } ? 1 : 0;
}

# true when the environment is fully set up and locked by de_boot()
sub de_env_init_done
{
  return $ENV_LOCKED ? 1 : 0;
}

sub de_root
{
  return de_env( 'ROOT' );
}

sub de_app_name
{
  return de_env( 'APP_NAME' );
}

sub de_app_dir
{
  return de_env( 'APP_DIR' );
}

sub de_log_dir
{
  return de_env( 'LOG_DIR' );
}

sub de_bundles
{
  return de_env( 'BUNDLES' );
}

sub de_bundles_dirs
{
  return de_env( 'BUNDLES_DIRS' );
}

# de_app_cfg( 'KEY', $default ) value from app.conf, default if missing or empty
sub de_app_cfg
{
  my $key = uc shift;
  my $def = shift; # default value

  my $cfg = de_env( 'APP_CFG' );

  return ( exists $cfg->{ $key } and $cfg->{ $key } ne '' ) ? $cfg->{ $key } : $def;
}

sub de_version
{
  return $VERSION;
}

### @INC #####################################################################

# de_inc_add( @dirs ) prepends dirs to @INC (in given order), skips existing
sub de_inc_add
{
  my %have = map { $_ => 1 } grep { ! ref } @INC;
  unshift @INC, grep { ! $have{ $_ }++ } @_;
  return scalar @INC;
}

sub de_inc_list
{
  return [ @INC ];
}

### EOF ######################################################################
1;
