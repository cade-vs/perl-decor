#!/usr/bin/perl
##############################################################################
##
##  Decor application machinery core
##  2014-2026 (c) Vladi Belperchinov-Shabanski "Cade"
##  <cade@noxrun.com> <cade@bis.bg> <cade@cpan.org>
##
##  LICENSE: GPLv2
##
##############################################################################
use strict;
use lib ( map { die "invalid DECOR_CORE_ROOT dir [$_]\n" unless -d; ( "$_/core/lib", "$_/shared/lib" ) } ( $ENV{ 'DECOR_CORE_ROOT' } || '/usr/local/decor' ) );
use open ':std', ':encoding(UTF-8)';

use Data::Tools;
#-use Data::Tools::Process 1.51;
use Data::Tools::Process 1.65; #cc20261218 pidfile_create() lock and EPERM stale check
use IO::Socket::INET; #cc20261217 port_is_free() for -restart
use Net::Tools                    1.60;
use Net::Tools::Socket::Protocols 1.60;
use POSIX qw( EPERM );
#-use Net::Waiter 2.21; #cc20261214 server (supervisor), connections are handled by the WORKER class
#cc20261216 Net::Waiter is loaded by Decor::Core::Net::Waiter below

use Decor::Core::Env;
use Decor::Core::Boot;
use Decor::Core::Debug;
use Decor::Core::Log;
use Decor::Core::DSN;
use Decor::Core::Subs;
use Decor::Core::Net::Waiter;
use Decor::Core::Net::Server::Worker;
use Decor::Core::Net::Server::Worker::App;
use Decor::Shared::Utils;

INIT { $| = 1; }

my $DEFAULT_SERVER_MODULE_PREFIX = "Decor::Core::Net::Server"; # it is really worker module prefix...
my $DEFAULT_WORKER_MODULE        = "App";

my $opt_app_name;
my $opt_no_fork = 0;
my $opt_prefork = 0;
my $opt_maxfork = 0;
my $opt_preload = 0;
my $opt_stop    = 0;
my $opt_restart = 0;
my $opt_listen_port = 42000;
my $opt_net_protocols = 'bjs'; # TODO: configuring the network server protocols (only -t now, no config file setting, see socket_protocols_allow())
my $worker_module = $DEFAULT_WORKER_MODULE;
my %opt_ssl;

my $opt_daemonize;

eval { require IO::Socket::SSL; };
my $no_ssl = $@ if $@;
chomp( $no_ssl ); #cc20261217 used in die messages which end with \n

our $help_text = <<END;
usage: $0 <options>
options:
    -p port    -- port number for incoming connections (default $opt_listen_port)
    -f         -- run in foreground (no fork) mode
    -k cnt     -- run in prefork mode, start initial 'cnt' processes
    -x cnt     -- fork maximum 'cnt' processes (also for prefork mode)
    -e app     -- application to serve (required, -e or -E)
                  app data is loaded on demand by the worker processes
    -E app     -- same as -e but preload all application data before
                  forking (for both forking and prefork modes)
    -t types   -- allowed network protocol types (default $opt_net_protocols)
                  j=json s=stacker e=sereal h=hash2str H=hash2str_url
                  b=binary p=storable (unsafe, trusted clients only)
                  * = all except p, *p = all
    -d         -- increase DEBUG level (can be used multiple times)
    -r[rsfc]   -- log to STDERR, extra flags can be combined (-rrc, -rsf):
                  r = also log to the single global log file
                  s = also log to split log files
                      (one per message type plus the global one), implies r
                  f = files only, no STDERR: implies r, can be used with s
                  c = use ANSI-colored log messages to any/all output
                  no -r logs only to the single global log file, no colors
    -u wrkmod  -- server worker module (default: App) AVOID IF UNSURE!
    -sc cert   -- file with SSL/X509 certificate
    -sk key    -- file with SSL/X509 certificate key
    -su bundle -- file with trusted SSL/X509 certificate issuers
                  if -su given, all clients' certificates will be verified!
    -z         -- daemonize process (detach from controlling terminal)
    -stop      -- same <app,wrkmod,port> server will be stopped only
    -restart   -- same as -stop but current server will be started
    --         -- end of options
notes:
  * options cannot be grouped: -fd is invalid, correct is: -f -d
  * each server serves only one application, given with -e or -E
  * -e will reload app data on each request in forking mode (dev mode)
  * -e in prefork mode enables lazy loading but no reload in the same worker
  * -r   is more like debug facility, enables STDERR
  * -rfc enables only log file but with colors
  * -rsc enables splot log files, STDERR and colors for all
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
    die "error: invalid process count [$opt_prefork] for -k, number expected\n" unless $opt_prefork =~ /^\d+\z/; #cc20261218
    $opt_prefork = 1 if $opt_prefork < 1; #cc20261218 -k means prefork mode, 0 would be forking mode
    print "status: option: run in prefork mode, spawning initial $opt_prefork processes\n";
    next;
    }
  #-if( /^-x\z/ )
  if( /^-x(\d+)?\z/ ) #cc20261217 same as -k and -p: -x4 or -x 4
    {
    #-$opt_maxfork = shift;
    $opt_maxfork = $1 // shift; #cc20261217
    die "error: invalid process count [$opt_maxfork] for -x, number expected\n" unless $opt_maxfork =~ /^\d+\z/; #cc20261218
    print "status: option: max fork $opt_maxfork processes\n";
    next;
    }
  if( /^-p(\d+)?\z/ )
    {
    $opt_listen_port = $1 // shift;
    #-die "error: invalid port [$opt_listen_port] for -p, number expected\n" unless $opt_listen_port =~ /^\d+\z/; #cc20261218
    die "error: invalid port [$opt_listen_port] for -p, number 1..65535 expected\n" unless $opt_listen_port =~ /^\d+\z/ and $opt_listen_port >= 1 and $opt_listen_port <= 65535; #cc20261218
    print "status: option: listening on port [$opt_listen_port]\n";
    next;
    }
  if( /^-u\z/ )
    {
    $worker_module = shift;
    # $server_module = uc( substr( $server_module, 0, 1 ) ) . lc( substr( $server_module, 1 ) );
    #-die "invalid server module name [$server_module] check -u parameter!\n" unless de_check_pkg_name( $server_module );
    die "error: invalid or missing server worker module name [$worker_module] for -u\n" unless de_check_pkg_name( $worker_module );
    print "status: option: using server worker module [${DEFAULT_SERVER_MODULE_PREFIX}::Worker::$worker_module]\n";
    next;
    }
  if( /^-r([rcsf]*)\z/ )
    {
    my $rflags = $1;
    $DE_LOG_TO_STDERR     = 1;
    $DE_LOG_TO_FILES      = 0;
    $DE_LOG_STDERR_COLORS = 0;

    $DE_LOG_TO_FILES      = 2 if index( $rflags, 'f' ) >= 0 and $DE_LOG_TO_FILES == 0; # disable STDERR log and enable global log
    $DE_LOG_TO_STDERR     = 0 if index( $rflags, 'f' ) >= 0; # disable STDERR log
    $DE_LOG_TO_FILES      = 2 if index( $rflags, 'r' ) >= 0; # enable log to files
    $DE_LOG_TO_FILES      = 1 if index( $rflags, 's' ) >= 0; # enable split files
    $DE_LOG_STDERR_COLORS = 1 if index( $rflags, 'c' ) >= 0; # enable colors for all logs

    #-print "status: option: forwarding logs to STDERR\n";
    print "status: option: forwarding logs to STDERR\n" if $DE_LOG_TO_STDERR; #cc20261218 not with -rf (files only)
    print "status: option: logging to " . ( $DE_LOG_TO_FILES == 1 ? "split log files" : "single global log file" ) . "\n" if $DE_LOG_TO_FILES; #cc20261218
    next;
    }
  if( /^-t\z/ )
    {
    $opt_net_protocols = shift;
    #cc20261218 protocol types are lowercase latin letters, unknown ones are reported later by socket_protocols_allow()
    die "error: invalid or missing network protocol types [$opt_net_protocols] for -t, lowercase letters expected\n" unless $opt_net_protocols =~ /^[a-z]+\z/;
    print "status: option: allowed network protocols [$opt_net_protocols]\n";
    next;
    }
  if( /^-sc\z/ )
    {
    #cc20261217 die messages end with \n (no "at ... line N.")
    die "error: SSL not available: $no_ssl\n" if $no_ssl;
    $opt_ssl{ 'SSL_cert_file' } = shift;
    die "error: cannot read SSL server certificate file [$opt_ssl{ 'SSL_cert_file' }]\n" unless -r $opt_ssl{ 'SSL_cert_file' };
    print "status: option: SSL server certificate file [$opt_ssl{ 'SSL_cert_file' }]\n";
    $opt_ssl{ 'SSL' } = 1;
    next;
    }
  if( /^-sk\z/ )
    {
    #cc20261217 die messages end with \n (no "at ... line N.")
    die "error: SSL not available: $no_ssl\n" if $no_ssl;
    $opt_ssl{ 'SSL_key_file' } = shift;
    die "error: cannot read SSL server certificate key [$opt_ssl{ 'SSL_key_file' }]\n" unless -r $opt_ssl{ 'SSL_key_file' };
    print "status: option: SSL server certificate key [$opt_ssl{ 'SSL_key_file' }]\n";
    $opt_ssl{ 'SSL' } = 1;
    next;
    }
  if( /^-su\z/ )
    {
    #cc20261217 die messages end with \n (no "at ... line N.")
    die "error: SSL not available: $no_ssl\n" if $no_ssl;
    $opt_ssl{ 'SSL_ca_file' } = shift;
    die "error: cannot read SSL server trusted certificates [$opt_ssl{ 'SSL_ca_file' }]\n" unless -r $opt_ssl{ 'SSL_ca_file' };
    print "status: option: SSL server trusted certificates [$opt_ssl{ 'SSL_ca_file' }]\n";
    $opt_ssl{ 'SSL_verify_mode' } = IO::Socket::SSL::SSL_VERIFY_PEER();
    $opt_ssl{ 'SSL' } = 1;
    next;
    }
  if( /^-(e)\z/i )
    {
    $opt_preload  = $1 eq 'E';
    #-$opt_app_name = lc shift @ARGV;
    #cc20261217 check app name right here, so a following option is not taken as name
    $opt_app_name = shift @ARGV;
    if( $opt_app_name !~ /^[A-Za-z_0-9]+\z/ )
      {
      print "error: invalid or missing application name [$opt_app_name] for -$1\n";
      exit 1;
      }
    $opt_app_name = lc $opt_app_name;
    print "status: option: serve application [$opt_app_name]\n";
    print "status: option: will preload all application data\n" if $opt_preload;
    next;
    }
  if( /^-d\z/ )
    {
    my $level = de_debug_inc();
    #-print "status: option: debug level raised, now is [$level] \n";
    print "status: option: debug level raised, now is [$level]\n"; #cc20261218 no space before \n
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
  if( /^-/ )
    {
    print "error: unknown option [$_], use -h for help\n";
    exit 1;
    }
  push @args, $_;
  }

# app name is mandatory (de_boot() needs it), clear message when missing
if( $opt_app_name eq '' )
  {
  print "error: application name is required, use -e app or -E app\n";
  exit 1;
  }

#cc20261217 app name format is checked when -e/-E is parsed
#-if( $opt_app_name !~ /^[A-Z_0-9]+\z/i )
#-  {
#-  print "error: invalid application name [$opt_app_name]\n";
#-  exit 1;
#-  }

#cc20261217 -sk/-su without server certificate cannot listen, fail early
if( $opt_ssl{ 'SSL' } and ! $opt_ssl{ 'SSL_cert_file' } )
  {
  print "error: SSL options (-sk, -su) require server certificate file (-sc)\n";
  exit 1;
  }

#-----------------------------------------------------------------------------

my %srv_opt = (

              PORT    => $opt_listen_port,
              NOFORK  => $opt_no_fork,
              PREFORK => $opt_prefork,
              MAXFORK => $opt_maxfork,

              SIGTERM_WAIT_TIME         => 8,
              SIGKILL_WHEN_TERM_TIMEOUT => 1,

              %opt_ssl

              );

de_boot( APP_NAME => $opt_app_name );
socket_protocols_allow( $opt_net_protocols );

my $server_file = perl_package_to_file( $DEFAULT_SERVER_MODULE_PREFIX );
my $server_pkg  = "${DEFAULT_SERVER_MODULE_PREFIX}::Worker::";
my $worker_pkg  = "$server_pkg$worker_module";
my $worker_file = perl_package_to_file( $worker_pkg );
my $log_prefix  = substr( $server_file, 0, length( $server_file ) - 3 );

de_set_log_prefix( $DEFAULT_SERVER_MODULE_PREFIX );

my $root = de_root();
my $pid_file = "$root/var/core/$opt_app_name\_$</pid/app_server/$worker_pkg.port$opt_listen_port";

if( -e $pid_file )
  {
  my $opid = int( file_load( $pid_file ) );

  if( ! $opt_stop and ! $opt_restart and $opid > 0 and ( kill( 0, $opid ) || $! == EPERM ) )
    {
    print "status: server [$worker_pkg] is already RUNNING with pid [$opid] pid file [$pid_file]\n";
    exit(221);
    }

  print "status: stopping server [$worker_pkg] pid [$opid] pid file [$pid_file]...\n" if $opid > 0;
  pidfile_kill_and_remove( $pid_file, 15, '4s', 9 ); # TERM, 4sec, KILL
  if( $opt_stop and ! $opt_restart )
    {
    print "status: exit\n";
    exit(222);
    }
  }
else
  {
  if( $opt_stop and ! $opt_restart )
    {
    print "status: server [$worker_pkg] NOT RUNNING, nothing to do...\n";
    exit(220);
    }
  }

my $free = 0;
my $FREE_LOOP_LIMIT = 32;
for( 1 .. $FREE_LOOP_LIMIT )
  {
  last if tcp_port_is_available( $opt_listen_port );
  my $sl = $FREE_LOOP_LIMIT - $_;
  print "status: waiting port [$opt_listen_port] to become available... [$sl] secs left\n";
  sleep( 1 );
  next if $sl;
  exit(223);
  }

if( $opt_preload )
  {
  print "info: preloading all data...\n";
  de_boot_preload();
  }
print "info: starting server [$worker_pkg] main listen loop on port [$opt_listen_port]...\n";

eval
  {
  require $worker_file;
  };
if( $@ )
  {
  print "error: cannot load server module [$worker_pkg] from file [$worker_file] reason [$@]\n";
  exit(111);
  }

daemonize() if $opt_daemonize;
de_reopen_logs();

if( pidfile_create( $pid_file, STALE_CHECK => 1 ) )
  {
  de_log( "error: cannot create pid file [$pid_file]" );
  exit( 230 );
  }

$srv_opt{ 'PID_ROOT'   } = $pid_file;
$srv_opt{ 'LOG_PREFIX' } = $log_prefix;
de_log( "status: server started with pid [$$]" );

$srv_opt{ 'WORKER' } = $worker_pkg;

my $err = Decor::Core::Net::Waiter->new( %srv_opt )->run();
if( $err == 100 )
  {
  de_log( "error: cannot open server port [$opt_listen_port]" );
  }
elsif( $err )
  {
  de_log( "error: server exited with error [$err]" );
  }
de_log( "status: exit" );
pidfile_remove( $pid_file );

if( opendir( my $dh, "$pid_file.d" ) )
  {
  for( readdir( $dh ) )
    {
    next unless /\d+/;
    my $wpf = "$pid_file.d/$_";
    de_log( "status: removing stale worker pid file [$wpf]" );
    unlink( $wpf ) ;
    }
  closedir( $dh );
  }
rmdir( "$pid_file.d" );

