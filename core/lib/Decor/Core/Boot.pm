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
##  core boot: sets up the environment and links all core parts together
##
##  used only by the outside world (scripts, servers, tests), no Decor::Core
##  module may use Boot, Boot may use any of them
##
##  de_boot() resolves root, app dir, log dir, app config, bundles, @INC,
##  stores results in Decor::Core::Env (set once, then locked) and links
##  description source for Decor::Shared::Describe
##
##############################################################################
package Decor::Core::Boot;
use strict;

use Exporter;
our @ISA    = qw( Exporter );
our @EXPORT = qw(

                de_boot
                de_boot_preload

                );

#-use Data::Lock qw( dlock ); #cc20261215 no dlock here, de_env_setup() locks
use Exception::Sink;
use Data::Tools 1.09;

use Decor::Shared::Utils;
use Decor::Shared::Config;
use Decor::Shared::Types;
use Decor::Shared::Describe;
use Decor::Core::Env;
use Decor::Core::Log;
use Decor::Core::Loader;
use Decor::Core::Loader::Table;
use Decor::Core::Loader::Menu;

##############################################################################

#-# de_boot( APP_NAME => 'app', LOG_PREFIX => 'prefix', ROOT => '/path', PRELOAD => 1 )
# de_boot( APP_NAME => 'app', LOG_PREFIX => 'prefix', PRELOAD => 1 ) #cc20261215 ROOT option removed
#
#   APP_NAME    required, application name
#   LOG_PREFIX  optional, log dir sub-directory (name only) #cc20261215
#-#   ROOT        optional, decor root dir, default DECOR_CORE_ROOT program
#-#               environment variable or /usr/local/decor
#   PRELOAD     optional, preload all tables descriptions and menus
#
#cc20261215 decor root dir is DECOR_CORE_ROOT program environment variable or
#cc20261215 /usr/local/decor, the same as scripts use for their "use lib", a
#cc20261215 ROOT option could name another installation than the loaded modules
#
#cc20261215 the first successful environment setup (de_env_setup() below)
#cc20261215 binds the process to that app for its whole life, any later
#cc20261215 de_boot() booms. a boot which fails before the environment setup
#cc20261215 booms and leaves no environment, de_boot() may be called again

#cc20261215 de_boot() options, any other option booms
my %BOOT_OPTIONS = map { $_ => 1 } qw( APP_NAME LOG_PREFIX PRELOAD );

sub de_boot
{
  my %init = @_;

  #cc20261215 unknown options boom (i.e. removed ROOT), they would be silently ignored
  for my $opt ( sort keys %init )
    {
    boom "error: unknown de_boot() option [$opt]" unless exists $BOOT_OPTIONS{ $opt };
    }

  if( de_env_init_done() ) #cc20261215 de_init_done() renamed in Env.pm
    {
    my $booted_app_name = de_app_name();
    boom "error: system already booted as [$booted_app_name] cannot be rebooted inside the same process space"; #cc20261215 error: prefix
#-    return undef; # unreached #cc20261215 boom never returns
    }

  my $app_name = $init{ 'APP_NAME' };
  boom "error: invalid APP_NAME [$app_name]" unless de_check_name( $app_name ); #cc20261215 error: prefix

  data_tools_set_text_io_utf8();

  # --- root ------------------------------------------------------------------

#-  my $root = $init{ 'ROOT' } || $ENV{ 'DECOR_CORE_ROOT' } || '/usr/local/decor';
#-  boom "invalid ROOT directory [$root] use either [/usr/local/decor] or DECOR_CORE_ROOT env var" unless $root ne '' and -d $root;
  #cc20261215 no ROOT option, $root is never empty (default), error: prefix
  my $root = $ENV{ 'DECOR_CORE_ROOT' } || '/usr/local/decor';
  boom "error: invalid ROOT directory [$root] use either [/usr/local/decor] or DECOR_CORE_ROOT env var" unless -d $root;

  de_inc_add( "$root/core/lib", "$root/shared/lib" );

  # --- application -----------------------------------------------------------

  # TODO: move app dir entirely out of decor dir structure
  my ( $app_dir ) = grep { -d } ( "$root/apps/$app_name", "$root/apps/$app_name-app-decor", "$root/apps/decor-app-$app_name" );
  boom "error: cannot find/access application [$app_name] app dir in root [$root]" unless $app_dir; #cc20261215 error: prefix

  # --- log dir ---------------------------------------------------------------

  my $log_prefix = $init{ 'LOG_PREFIX' };
#-  my $log_dir = "$root/var/core/$app_name\_$</log/$log_prefix/";
  #cc20261215 no double slash without LOG_PREFIX, LOG_PREFIX must be a plain name (no ../ etc.)
  boom "error: invalid LOG_PREFIX [$log_prefix]" if $log_prefix ne '' and ! de_check_name( $log_prefix );
  my $log_dir = "$root/var/core/$app_name\_$</log/" . ( $log_prefix ne '' ? "$log_prefix/" : '' );
  dir_path_ensure( $log_dir ) or boom "error: cannot find/access log dir [$log_dir] for app [$app_name] path [$app_dir]"; #cc20261215 error: prefix

  # --- application config ----------------------------------------------------

  # FIXME: common simple config load for arbitrary config files
  my $cfg = -e "$app_dir/etc/app.conf" ? de_config_load_file( "$app_dir/etc/app.conf" ) : undef; # app.conf is optional
  my %app_cfg = $cfg ? %{ $cfg->{ '@' }{ '@' } } : ();
#-  dlock \%app_cfg; #cc20261215 de_env_setup() locks all settings deeply

  # --- bundles ---------------------------------------------------------------

  #cc20261218 comment fixed: %app_cfg is not locked here yet, no USE means no bundles
  my @bundles = sort grep { $_ ne '' } split /[\s\,]+/, exists $app_cfg{ 'USE' } ? $app_cfg{ 'USE' } : ''; # no USE in app.conf: no bundles
  # FIXME: should allow excluding bundles for temporary or debug with "-bundle" f.e.

  # FIXME: should be used explicitly with use bundles?
  # unshift @bundles, sort ( read_dir_entries( "$app_dir/bundles" ) );

  my @bundles_dirs;
  my @inc;
  my @etc;

  for my $bundle ( @bundles )
    {
    boom "error: invalid bundle name [$bundle], check USE in app.conf" unless de_check_name_ext( $bundle ); #cc20261218 no "!" inside the message
#-    # FIXME: bad logic, should not complain if no bundles are used at all,
#-    # report locations and bundle name for other "not-found" errors
    # FIXME: report searched locations in "bundle not found" error #cc20261215 no bundles case is fine
    my $found;
    for my $bundle_dir ( ( "$app_dir/bundles", "$root/bundles" ) )
      {
      if( -d "$bundle_dir/$bundle" )
        {
        my $bd = "$bundle_dir/$bundle";
        push @bundles_dirs, $bd;
        push @inc, "$bd/lib";
        push @etc, "$bd/etc";
        $found = 1;
        last;
        }
      }
    if( ! $found )
      {
      boom "error: bundle not found [$bundle]"; #cc20261218 no parens, as the other booms
      }
    }

  push @inc, "$app_dir/lib";
  push @etc, "$app_dir/etc";

  my @etc_dirs = ( @etc, "$root/core/etc" );

#cc20261215 de_env_setup() locks all settings deeply
#-  dlock \@bundles;
#-  dlock \@bundles_dirs;
#-  dlock \@inc;
#-  dlock \@etc_dirs;

  de_inc_add( @inc );

  # --- store -----------------------------------------------------------------

  #cc20261215 utf8 layers
  #cc20261218 comment rewrapped, cc mark moved above
  # all checks above passed, store everything at once, a failed boot leaves
  # the environment store empty (only @INC, the log dir and STDIO utf8 layers
  # are touched above)
  # the environment is set and locked at once
  Decor::Core::Env::de_env_setup( {
                              ROOT         => $root,
                              APP_NAME     => $app_name,
                              APP_DIR      => $app_dir,
                              LOG_DIR      => $log_dir,
                              APP_CFG      => \%app_cfg,
                              BUNDLES      => \@bundles,
                              BUNDLES_DIRS => \@bundles_dirs,
                              LIB_DIRS     => \@inc,
                              ETC_DIRS     => \@etc_dirs,
                              } );

  # --- shared setup ----------------------------------------------------------

  type_set_format( { NAME => 'UTIME' }, 'YMD24' );

  # --- links -----------------------------------------------------------------

  loader_reset();
  des_set_source( \&load_table );

  # --- done ------------------------------------------------------------------

  de_boot_preload() if $init{ 'PRELOAD' };

  return 1;
}

sub de_boot_preload
{
  boom "error: system needs to be booted first before preload is available" unless de_env_init_done(); #cc20261215 error: prefix, grammar
  load_tables_preload();
  load_menus_preload();
  return 1;
}

### EOF ######################################################################
1;
