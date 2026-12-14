#!/usr/bin/perl
##############################################################################
##
##  Decor application machinery core
##  2014-2021 (c) Vladi Belperchinov-Shabanski "Cade"
##  <cade@noxrun.com> <cade@bis.bg> <cade@cpan.org>
##
##  LICENSE: GPLv2
##
##############################################################################
use strict;
use lib ( map { die "invalid DECOR_CORE_ROOT dir [$_]\n" unless -d; ( "$_/core/lib", "$_/shared/lib" ) } ( $ENV{ 'DECOR_CORE_ROOT' } || '/usr/local/decor' ) );
use open ':std', ':encoding(UTF-8)';

use Data::Tools;
use Data::Tools::Process 1.51;
use Net::Tools::Socket::Protocols 1.60;
use Net::Waiter 2.21; #cc20261214 server (supervisor), connections are handled by the WORKER class

use Decor::Core::Env;
use Decor::Core::Boot;
use Decor::Core::Debug;
use Decor::Core::Log;
use Decor::Core::DSN;
use Decor::Core::Subs;
use Decor::Core::Net::Server::App;
use Decor::Shared::Utils;

INIT { $| = 1; }

#cc20261214 Net::Waiter 2.x server with Decor logging (fork errors, listen
#cc20261214 socket errors etc. go to the Decor log instead of STDERR)
{
package Decor::Core::Net::Waiter;
use parent -norequire, qw( Net::Waiter );
use Decor::Core::Log;

sub log       { shift; de_log( $_ )       for @_; }
sub log_debug { shift; de_log_debug( $_ ) for @_; }
}

my $DEFAULT_SERVER_MODULE_PREFIX = "Decor::Core::Net::Server::";
my $DEFAULT_SERVER_MODULE        = "App";

my $opt_app_name;
my $opt_no_fork = 0;
my $opt_prefork = 0;
my $opt_maxfork = 0;
my $opt_preload = 0;
my $opt_stop    = 0;
my $opt_restart = 0;
my $opt_listen_port = 42000;
my $opt_net_protocols = 'bjs'; # TODO: configuring the network server protocols (only -t now, no config file setting, see socket_protocols_allow())
my $server_module = $DEFAULT_SERVER_MODULE;
my %opt_ssl;

my $opt_daemonize;

eval { require IO::Socket::SSL; };
my $no_ssl = $@ if $@;

our $help_text = <<END;
usage: $0 <options>
options:
    -p port    -- port number for incoming connections (default $opt_listen_port)
    -f         -- run in foreground (no fork) mode
    -k cnt     -- run in prefork mode, start initial 'cnt' processes.
    -x cnt     -- fork maximum 'cnt' processes (also for prefork mode)
    -e app     -- preload application (will serve only single app)
    -t types   -- allowed network protocol types (default $opt_net_protocols)
                  j=json s=stacker e=sereal h=hash2str H=hash2str_url
                  b=binary p=storable (unsafe, trusted clients only)
                  * = all except p, *p = all
    -d         -- increase DEBUG level (can be used multiple times)
    -r         -- log to STDERR
    -rr        -- log to both files and STDERR
    -rc        -- use ANSI-colored STDERR log messages (same as -rrc)
    -g         -- use single log file (no detail split)
    -u srvmod  -- server module (default: App) AVOID IF UNSURE! USE -e FIRST!
    -sc cert   -- file with SSL/X509 certificate
    -sk key    -- file with SSl/X509 certificate key
    -su bundle -- file with trusted SSL/X509 certificate issuers
                  if -su given, all clients' certificates will be verified!
    -z         -- daemonize process (detach from controlling terminal)
    -stop      -- same <system,srvmod,port> server will be stopped only
    -restart   -- same as -stop but current server will be started
    --         -- end of options
notes:
  * without -e, application name is taken from the remote client (CAPS)
  * options cannot be grouped: -fd is invalid, correct is: -f -d
END

if( @ARGV == 0 )
  {
  print $help_text;
  exit;
  }

our @args;
while( @ARGV )
  {
  $_ = shift;
  if( /^--+\z/io )
    {
    push @args, @ARGV;
    last;
    }
  if( /^-f\z/ )
    {
    $opt_no_fork = 1;
    print "status: option: run in foreground (no fork) mode\n";
    next;
    }
  if( /^-k(\d+)?\z/ )
    {
    $opt_prefork = $1 // shift;
    print "status: option: run in prefork mode, spawning initial $opt_prefork processes\n";
    next;
    }
  if( /^-x\z/ )
    {
    $opt_maxfork = shift;
    print "status: option: max fork $opt_maxfork processes\n";
    next;
    }
  if( /^-p(\d+)?\z/ )
    {
    $opt_listen_port = $1 // shift;
    print "status: option: listening on port [$opt_listen_port]\n";
    next;
    }
  if( /^-u\z/ )
    {
    die "-e must be specified before -u!\n" unless $opt_preload;
    $server_module = shift;
    # $server_module = uc( substr( $server_module, 0, 1 ) ) . lc( substr( $server_module, 1 ) );
    die "invalid server module name [$server_module] check -u parameter!\n" unless de_check_pkg_name( $server_module );
    print "status: option: using server module [$DEFAULT_SERVER_MODULE_PREFIX$server_module]\n";
    next;
    }
  if( /^-r(r)?(c)?\z/ )
    {
    # FIXME: cleanup logic
    $DE_LOG_TO_STDERR = 1;
    $DE_LOG_TO_FILES  = ( $1 or $2 ) ? 1 : 0; # -rc is the same as -rrc, see help
    $DE_LOG_STDERR_COLORS = $2 ? 1 : 0;
    print "status: option: forwarding logs to STDERR\n";
    next;
    }
  if( /^-g\z/ )
    {
    # FIXME: cleanup logic
    $DE_LOG_TO_FILES  = 2;
    next;
    }
  if( /^-t\z/ )
    {
    $opt_net_protocols = shift;
    print "status: option: allowed network protocols [$opt_net_protocols]\n";
    next;
    }
  if( /^-sc\z/ )
    {
    die "error: SSL not available: $no_ssl" if $no_ssl;
    $opt_ssl{ 'SSL_cert_file' } = shift;
    die "error: cannot read SSL server certificate file [$opt_ssl{ 'SSL_cert_file' }]" unless -r $opt_ssl{ 'SSL_cert_file' };
    print "status: option: SSL server certificate file [$opt_ssl{ 'SSL_cert_file' }]\n";
    $opt_ssl{ 'SSL' } = 1;
    next;
    }
  if( /^-sk\z/ )
    {
    die "error: SSL not available: $no_ssl" if $no_ssl;
    $opt_ssl{ 'SSL_key_file' } = shift;
    die "error: cannot read SSL server certificate key [$opt_ssl{ 'SSL_key_file' }]" unless -r $opt_ssl{ 'SSL_key_file' };
    print "status: option: SSL server certificate key [$opt_ssl{ 'SSL_key_file' }]\n";
    $opt_ssl{ 'SSL' } = 1;
    next;
    }
  if( /^-su\z/ )
    {
    die "error: SSL not available: $no_ssl" if $no_ssl;
    $opt_ssl{ 'SSL_ca_file' } = shift;
    die "error: cannot read SSL server trusted certificates [$opt_ssl{ 'SSL_ca_file' }]" unless -r $opt_ssl{ 'SSL_ca_file' };
    print "status: option: SSL server trusted certificates [$opt_ssl{ 'SSL_ca_file' }]\n";
    $opt_ssl{ 'SSL_verify_mode' } = IO::Socket::SSL::SSL_VERIFY_PEER();
    $opt_ssl{ 'SSL' } = 1;
    next;
    }
  if( /^-e\z/ )
    {
    $opt_preload  = 1;
    $opt_app_name = lc shift @ARGV;
    print "status: option: preload application, will serve single app\n";
    next;
    }
  if( /^-d\z/ )
    {
    my $level = de_debug_inc();
    print "status: option: debug level raised, now is [$level] \n";
    next;
    }
  if( /^-z\z/ )
    {
    $opt_daemonize++;
    print "status: option: going daemon... :>\n";
    next;
    }
  if( /^-stop\z/ )
    {
    $opt_stop++;
    print "status: option: server STOP is requested.\n";
    next;
    }
  if( /^-restart\z/ )
    {
    $opt_stop++;
    $opt_restart++;
    print "status: option: server RESTART is requested.\n";
    next;
    }
  if( /^(--?h(elp)?|help)\z/io )
    {
    print $help_text;
    exit;
    }
  push @args, $_;
  }


if( $opt_preload )
  {
  if( $opt_app_name =~ /^[A-Z_0-9]+\z/i )
    {
    print "info: application name in use [$opt_app_name]\n";
    }
  else
    {
    print "error: invalid application name [$opt_app_name]\n";
    exit 1;
    }
  }

#-----------------------------------------------------------------------------

my %srv_opt = (

              PORT    => $opt_listen_port,
              NOFORK  => $opt_no_fork,
              PREFORK => $opt_prefork,
              MAXFORK => $opt_maxfork,

              %opt_ssl

              );

if( $opt_preload )
  {
  de_boot( APP_NAME => $opt_app_name, PRELOAD => 1 );
  }
else
  {
  # serving multiple apps, boot on request with app name from the remote client
  subs_set_boot_handler( sub { de_boot( APP_NAME => shift ) } );
  }
socket_protocols_allow( $opt_net_protocols );

my $server_pkg  = "$DEFAULT_SERVER_MODULE_PREFIX$server_module";
my $server_file = perl_package_to_file( $server_pkg );

de_set_log_prefix( perl_package_to_file( $server_module ) );

print "info: starting server [$server_pkg] main listen loop on port [$opt_listen_port]...\n";

# root is known only after de_boot(), otherwise the same as in de_boot()
my $root = de_init_done() ? de_root() : $ENV{ 'DECOR_CORE_ROOT' } || '/usr/local/decor';
my $pid_app  = $opt_app_name ne '' ? $opt_app_name : '_all'; # multi-app server (no -e) has its own pid dir
my $pid_root = "$root/var/core/$pid_app\_$</pid/app_server/$server_pkg.port$opt_listen_port";

if( -e $pid_root )
  {
  if( $opt_stop )
    {
    pidfile_kill_and_remove( $pid_root, 15, '4s', 9 ); # TERM, 4sec, KILL
    exit(222) unless $opt_restart;
    }
  else
    {
    my $opid = int( file_load( $pid_root ) );
    if( kill( 0, $opid ) )
      {
      print "server already running with pid file: $pid_root\n";
      print "use -restart to stop it before starting new one.\n";
      exit(211);
      }
    else
      {
      unlink( $pid_root );
      }
    }
  }
else
  {
  exit(212) if $opt_stop and ! $opt_restart;
  }

eval
  {
  require $server_file;
  };
if( $@ )
  {
  print "error: cannot load server module [$server_pkg] from file [$server_file] reason [$@]\n";
  exit(111);
  }

daemonize() if $opt_daemonize;
de_reopen_logs();

pidfile_create( $pid_root );

$srv_opt{ 'PID_ROOT' } = $pid_root;

print "status: server started with pid [$$]\n";
use Data::Dumper;
print Dumper( \%srv_opt );
#-my $server = new $server_pkg %srv_opt; #cc20261214
#cc20261214 Net::Waiter 2.x: server and worker are separate, $server_pkg is
#cc20261214 the worker class (Net::Waiter::Worker subclass), all options,
#cc20261214 PID_ROOT too, are passed to the worker objects
$srv_opt{ 'WORKER' } = $server_pkg;

my $err = Decor::Core::Net::Waiter->new( %srv_opt )->run();
print "error: cannot open server port [$opt_listen_port]\n" if $err;

print "status: exit\n" if $err;
pidfile_remove( $pid_root );
rmdir( "$pid_root.d" );
