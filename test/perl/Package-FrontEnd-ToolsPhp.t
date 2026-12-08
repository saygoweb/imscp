#!/usr/bin/perl

# Package::FrontEnd::ToolsPhp: builds the tools' PHP-FPM instances and pools
# from what each tool declared during setup.
#
#   prove -Iengine/PerlLib -Iengine/PerlVendor test/perl
#
# Real iMSCP::PhpFpm::Instance, every root in a temp dir, service recorded,
# chown and dpkg-query stubbed.

use strict;
use warnings;
use FindBin;
use File::Copy qw/ copy /;
use File::Path qw/ make_path /;
use File::Temp qw/ tempdir /;
use Test::More;

BEGIN {
    # ToolsPhp reports through iMSCP::Debug::error; keep it quiet and record.
    require iMSCP::Debug;
}
use Package::FrontEnd::ToolsPhp;
use iMSCP::PhpFpm::Instance;

{
    package RecordingService;
    sub new { bless { calls => [], running => {}, fail => {} }, shift }
    sub isSystemd { 1 }
    sub getProvider { $_[0] }
    sub daemonReload { 0 }
    for my $m ( qw/ start stop restart reload enable disable / ) {
        no strict 'refs';
        *{$m} = sub {
            my ( $self, $name ) = @_;
            push @{ $self->{calls} }, [ $m, $name ];
            die( "$m $name failed\n" ) if $self->{fail}{$m}{$name};
            $self->{running}{$name} = 1 if $m eq 'start' || $m eq 'restart';
            delete $self->{running}{$name} if $m eq 'stop';
            1;
        };
    }
    sub isRunning { $_[0]{running}{ $_[1] } ? 1 : 0 }
}

my $repo = "$FindBin::Bin/../..";
sub slurp { local ( @ARGV, $/ ) = @_; <> }
sub spew { open my $fh, '>', $_[0] or die "$_[0]: $!"; print {$fh} $_[1]; close $fh }

my %tplVars = (
    CHKROOTKIT_LOG => '/var/log/chkrootkit.log', CONF_DIR => '/etc/imscp', DOMAIN => 'panel.test',
    DISTRO_OPENSSL_CNF => '/etc/ssl/openssl.cnf', DISTRO_CA_BUNDLE => '/etc/ssl/certs/ca.crt',
    FRONTEND_FCGI_CHILDREN => 5, FRONTEND_FCGI_MAX_REQUEST => 1000, FRONTEND_GROUP => 'vu2000',
    FRONTEND_USER => 'vu2000', MTA_VIRTUAL_MAIL_DIR => '/var/mail/virtual', PEAR_DIR => '/usr/share/php',
    RKHUNTER_LOG => '/var/log/rkhunter.log', TIMEZONE => 'UTC'
);

# A fresh coordinator in a sandbox. PHP 7.4, 8.0 and 8.4 are "installed".
sub fresh
{
    my ( %opts ) = @_;
    my $root = tempdir( CLEANUP => 1 );
    make_path( map { "$root/$_" } qw{ etc/php etc/systemd/system lib/systemd/system usr/sbin web cfg } );
    for my $v ( @{ $opts{installed} // [ qw/ 7.4 8.0 8.4 / ] } ) {
        ( my $unit = slurp( "$FindBin::Bin/fixtures/php8.4-fpm.service" )) =~ s/8\.4/$v/g;
        spew( "$root/lib/systemd/system/php$v-fpm.service", $unit );
        spew( "$root/usr/sbin/php-fpm$v", "#!/bin/sh\n" );
        chmod 0755, "$root/usr/sbin/php-fpm$v";
    }
    copy( "$repo/configs/debian/default/frontend/$_", "$root/cfg/$_" ) or die "$_: $!"
        for qw/ php.ini tools-php-fpm.conf tools-pool.conf /;

    no warnings 'once';
    undef $Package::FrontEnd::ToolsPhp::_instance;
    my $svc = RecordingService->new();
    my $tp = Package::FrontEnd::ToolsPhp->getInstance(
        etcPhpRoot     => "$root/etc/php",
        unitDir        => "$root/etc/systemd/system",
        distroUnitDirs => [ "$root/etc/systemd/system", "$root/lib/systemd/system" ],
        service        => $svc,
        sbinDir        => "$root/usr/sbin",
        runDir         => "$root/run/imscp/tools",
        cacheRoot      => "$root/cache/imscp_tools",
        cfgDir         => "$root/cfg",
        tplVars        => { %tplVars, HOME_DIR => "$root/web", WEB_DIR => "$root/web" },
        chown          => sub { 1 },
        packageVersion => $opts{packageVersion} // sub { "1:$_[0]-1" },
    );
    ( $tp, $root, $svc );
}

sub instance
{
    iMSCP::PhpFpm::Instance->new(
        version => $_[1], name => 'imscp_tools', etcPhpRoot => "$_[0]/etc/php", unitDir => "$_[0]/etc/systemd/system"
    );
}

subtest 'socketFor' => sub {
    my ( $tp ) = fresh();
    is $tp->socketFor( 'phpmyadmin' ), 'unix:/run/imscp/tools/phpmyadmin.sock';
};

subtest 'apply() builds one instance per version and one pool per tool' => sub {
    my ( $tp, $root, $svc ) = fresh();
    is $tp->addTool( 'phpmyadmin', { version => '8.4', php_values => { memory_limit => '512M' } } ), 0;
    is $tp->addTool( 'monstaftp', { version => '7.4' } ), 0;
    is $tp->apply(), 0, 'apply ok';

    my $i84 = instance( $root, '8.4' );
    my $i74 = instance( $root, '7.4' );
    is_deeply [ $i84->pools ], [ 'phpmyadmin' ];
    is_deeply [ $i74->pools ], [ 'monstaftp' ];
    ok -f $i84->unitPath, '8.4 unit written';

    my $pool = slurp( $i84->poolDir . '/phpmyadmin.conf' );
    like $pool, qr{^listen = \Q$root\E/run/imscp/tools/phpmyadmin\.sock$}m, 'own socket';
    like $pool, qr{^php_value\[session\.save_path\] = \Q$root\E/web/data/sessions/phpmyadmin$}m, 'own sessions';
    like $pool, qr{^php_value\[memory_limit\] = 512M$}m, 'tool value appended';
    like $pool, qr{^php_admin_value\[opcache\.file_cache\] = \Q$root\E/cache/imscp_tools/phpmyadmin$}m, 'file cache on 8.4';
    ok -d "$root/cache/imscp_tools/phpmyadmin", 'cache dir made';
    ok -d "$root/web/data/sessions/phpmyadmin", 'session dir made';

    unlike slurp( $i74->poolDir . '/monstaftp.conf' ), qr/opcache\.file_cache/, 'no file cache on 7.4';

    my $ini = slurp( $i84->fpmDir . '/php.ini' );
    like $ini, qr/^opcache\.memory_consumption = 128$/m;
    like $ini, qr/^opcache\.max_accelerated_files = 20000$/m;
    like $ini, qr/^opcache\.validate_timestamps = 1$/m, 'edited files are seen';
    like $ini, qr/^opcache\.revalidate_freq = 60$/m, 'within a minute';
    unlike $ini, qr/^opcache\.validate_timestamps = 0$/m, 'no second validate_timestamps line';

    my %started = map { $_->[1] => 1 } grep { $_->[0] eq 'start' } @{ $svc->{calls} };
    ok $started{'php8.4-fpm-imscp_tools'} && $started{'php7.4-fpm-imscp_tools'}, 'both started';
    is slurp( $i84->confDir . '/.imscp-php-package-version' ), '1:8.4-1', 'package version recorded';
};

subtest 'no file cache on 8.0 even when asked' => sub {
    my ( $tp, $root ) = fresh();
    isnt $tp->addTool( 'x', { version => '8.0', php_admin_values => { 'opcache.file_cache' => '/tmp' } } ), 0, 'refused';
    is $tp->addTool( 'x', { version => '8.0' } ), 0;
    is $tp->apply(), 0;
    unlike slurp( instance( $root, '8.0' )->poolDir . '/x.conf' ), qr/opcache\.file_cache/;
};

subtest 'forbidden and malformed declarations are refused' => sub {
    my ( $tp ) = fresh();
    isnt $tp->addTool( 'forbiddentool', { version => '8.4', php_values => { user => 'root' } } ), 0, 'user';
    like iMSCP::Debug::getLastError(), qr/'forbiddentool'.*user/, 'a forbidden key names the tool and the key';
    isnt $tp->addTool( 'x', { version => '8.4', php_admin_values => { open_basedir => '/' } } ), 0, 'open_basedir';
    isnt $tp->addTool( 'x', { version => '8.4', php_values => { 'listen.mode' => '0666' } } ), 0, 'listen.*';
    isnt $tp->addTool( 'x', { version => '8.4', php_values => { a => "1\nuser = root" } } ), 0, 'newline in value';
    isnt $tp->addTool( 'x', { version => '8.4', php_values => { "a]\n" => 1 } } ), 0, 'bad key';
    isnt $tp->addTool( 'x', { version => '8' } ), 0, 'bad version';
    isnt $tp->addTool( 'X Y', { version => '8.4' } ), 0, 'bad tool name';
    like iMSCP::Debug::getLastError(), qr/X Y/, 'error names the tool';
};

subtest 'a version that is not installed fails naming the tool' => sub {
    my ( $tp ) = fresh( installed => [ '7.4' ] );
    is $tp->addTool( 'net2ftp', { version => '8.5' } ), 0;
    isnt $tp->apply(), 0, 'apply fails';
    like iMSCP::Debug::getLastError(), qr/net2ftp.*8\.5/s;
};

subtest 'apply() twice is stable' => sub {
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    is $tp->apply(), 0;
    my $before = slurp( instance( $root, '8.4' )->poolDir . '/phpmyadmin.conf' );
    is $tp->apply(), 0, 'second run ok';
    is slurp( instance( $root, '8.4' )->poolDir . '/phpmyadmin.conf' ), $before, 'same pool';
};

subtest 'apply() empties the tool caches' => sub {
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->apply();
    make_path( "$root/cache/imscp_tools/phpmyadmin/0123456789abcdef0123456789abcdef" );
    spew( "$root/cache/imscp_tools/phpmyadmin/0123456789abcdef0123456789abcdef/x.bin", 'x' );
    $tp->apply();
    ok -d "$root/cache/imscp_tools/phpmyadmin", 'dir kept';
    ok !-e "$root/cache/imscp_tools/phpmyadmin/0123456789abcdef0123456789abcdef", 'emptied';
};

subtest 'a tool that moves version leaves its old instance, which is removed when empty' => sub {
    my ( $tp, $root, $svc ) = fresh();
    $tp->addTool( 'roundcube', { version => '7.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    $tp->apply();

    # Next setup run: a new process, a fresh declaration set.
    no warnings 'once';
    my %attrs = %{ $tp };
    undef $Package::FrontEnd::ToolsPhp::_instance;
    $tp = Package::FrontEnd::ToolsPhp->getInstance( map { $_ => $attrs{$_} } grep { $_ ne 'tools' } keys %attrs );
    $tp->addTool( 'roundcube', { version => '8.4' } );
    is $tp->apply(), 0;
    is_deeply [ instance( $root, '8.4' )->pools ], [ 'roundcube' ], 'roundcube on 8.4';
    ok !-e instance( $root, '7.4' )->confDir, 'empty 7.4 instance removed';
    ok !-e instance( $root, '7.4' )->unitPath, 'and its unit';
    ok !-e "$root/cache/imscp_tools/monstaftp", 'undeclared tool cache removed';
};

subtest 'dpkgPostInvokeTasks restarts only on a package change and never removes pools' => sub {
    my %pkg = ( '8.4' => '1:8.4.1-1' );
    my ( $tp, $root, $svc ) = fresh( packageVersion => sub { $pkg{ $_[0] } } );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->apply();

    # dpkg post-invoke runs in its own process: nothing declared.
    no warnings 'once';
    my %attrs = %{ $tp };
    undef $Package::FrontEnd::ToolsPhp::_instance;
    $tp = Package::FrontEnd::ToolsPhp->getInstance( map { $_ => $attrs{$_} } grep { $_ ne 'tools' } keys %attrs );

    @{ $svc->{calls} } = ();
    is $tp->dpkgPostInvokeTasks(), 0;
    is scalar( grep { $_->[0] eq 'restart' } @{ $svc->{calls} } ), 0, 'unchanged: no restart';

    $pkg{'8.4'} = '1:8.4.2-1';
    make_path( "$root/cache/imscp_tools/phpmyadmin/0123456789abcdef0123456789abcdef" );
    is $tp->dpkgPostInvokeTasks(), 0;
    is_deeply [ grep { $_->[0] eq 'restart' } @{ $svc->{calls} } ], [ [ 'restart', 'php8.4-fpm-imscp_tools' ] ], 'restarted';
    is slurp( instance( $root, '8.4' )->confDir . '/.imscp-php-package-version' ), '1:8.4.2-1', 'recorded';
    ok !-e "$root/cache/imscp_tools/phpmyadmin/0123456789abcdef0123456789abcdef", 'cache emptied';
    is_deeply [ instance( $root, '8.4' )->pools ], [ 'phpmyadmin' ], 'pool kept';
};

# The same coordinator as a new setup (or dpkg) process: nothing declared.
sub rerun
{
    my ( $tp ) = @_;
    no warnings 'once';
    my %attrs = %{ $tp };
    undef $Package::FrontEnd::ToolsPhp::_instance;
    Package::FrontEnd::ToolsPhp->getInstance( map { $_ => $attrs{$_} } grep { $_ ne 'tools' } keys %attrs );
}

subtest 'a tool moving version: every instance is stopped before any is started' => sub {
    my ( $tp, $root, $svc ) = fresh();
    $tp->addTool( 'roundcube', { version => '8.4' } );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    $tp->addTool( 'net2ftp', { version => '8.0' } );
    is $tp->apply(), 0;

    $tp = rerun( $tp );
    $tp->addTool( 'roundcube', { version => '7.4' } );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    @{ $svc->{calls} } = ();
    is $tp->apply(), 0, 'apply ok';

    my @calls = grep { $_->[0] =~ /^(?:start|stop|restart)$/ } @{ $svc->{calls} };
    my ( $lastStop ) = reverse grep { $calls[$_][0] eq 'stop' } 0 .. $#calls;
    my ( $firstStart ) = grep { $calls[$_][0] eq 'start' } 0 .. $#calls;
    ok defined $lastStop && defined $firstStart && $lastStop < $firstStart, 'all stops before the first start'
        or diag explain \@calls;
    is scalar( grep { $_->[0] eq 'restart' } @calls ), 0, 'no restart (a restart unlinks a socket another master holds)';
    my %stopped = map { $_->[1] => 1 } grep { $_->[0] eq 'stop' } @calls;
    ok $stopped{"php${_}-fpm-imscp_tools"}, "$_ stopped" for qw/ 7.4 8.0 8.4 /;
    my %started = map { $_->[1] => 1 } grep { $_->[0] eq 'start' } @calls;
    ok $started{"php${_}-fpm-imscp_tools"}, "$_ started" for qw/ 7.4 8.4 /;
    ok !$started{'php8.0-fpm-imscp_tools'}, 'stale 8.0 not started';
    ok !-e instance( $root, '8.0' )->confDir, 'stale 8.0 removed';
    is_deeply [ instance( $root, '7.4' )->pools ], [ qw/ monstaftp roundcube / ], 'roundcube on 7.4';
    is_deeply [ instance( $root, '8.4' )->pools ], [ 'phpmyadmin' ], 'and only there';
};

subtest 'an instance that fails to start does not stop the others' => sub {
    my ( $tp, $root, $svc ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    $svc->{fail}{start}{'php7.4-fpm-imscp_tools'} = 1;
    isnt $tp->apply(), 0, 'apply fails';
    like iMSCP::Debug::getLastError(), qr/php7\.4-fpm-imscp_tools/, 'names the service';
    ok $svc->isRunning( 'php8.4-fpm-imscp_tools' ), '8.4 started anyway';
    ok -e instance( $root, '8.4' )->confDir . '/.imscp-php-package-version', '8.4 version recorded';
    ok !-e instance( $root, '7.4' )->confDir . '/.imscp-php-package-version', '7.4 version not recorded';
};

subtest 'the cache root and its parents stay reachable; the tool leaf is private' => sub {
    my $umask = umask( 022 );
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    is $tp->apply(), 0;
    umask( $umask );
    my $mode = sub { sprintf( '%04o', ( stat( $_[0] ))[2] & 07777 ) };
    is $mode->( "$root/cache" ), '0755', 'parent 0755';
    is $mode->( "$root/cache/imscp_tools" ), '0755', 'cache root 0755';
    is $mode->( "$root/cache/imscp_tools/phpmyadmin" ), '0700', 'leaf 0700';
};

subtest 'the instance php.ini has every placeholder rendered' => sub {
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    is $tp->apply(), 0;
    my $ini = slurp( instance( $root, '8.4' )->fpmDir . '/php.ini' );
    unlike $ini, qr/\{[A-Z_]+\}/, 'no placeholder left';
    like $ini, qr/^date\.timezone\s*=\s*UTC\s*$/m, 'timezone rendered';
};

subtest 'a missing distribution unit fails naming the tool, version and unit' => sub {
    my ( $tp, $root ) = fresh();
    unlink "$root/lib/systemd/system/php8.4-fpm.service" or die $!;
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    isnt $tp->apply(), 0, 'apply fails';
    my $err = iMSCP::Debug::getLastError();
    like $err, qr/phpmyadmin/, 'names the tool';
    like $err, qr/PHP 8\.4/, 'and the version';
    like $err, qr/php8\.4-fpm\.service/, 'and the unit';
};

subtest 'dpkgPostInvokeTasks skips an uninstalled version and restarts the others' => sub {
    my %pkg = ( '7.4' => '1:7.4.1-1', '8.4' => '1:8.4.1-1' );
    my ( $tp, $root, $svc ) = fresh( packageVersion => sub { $pkg{ $_[0] } } );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    is $tp->apply(), 0;

    $tp = rerun( $tp );
    delete $pkg{'7.4'};
    unlink "$root/usr/sbin/php-fpm7.4" or die $!;
    $svc->{fail}{restart}{'php7.4-fpm-imscp_tools'} = 1;
    $pkg{'8.4'} = '1:8.4.2-1';
    @{ $svc->{calls} } = ();
    is $tp->dpkgPostInvokeTasks(), 0, 'no failure';
    is_deeply [ grep { $_->[0] eq 'restart' } @{ $svc->{calls} } ], [ [ 'restart', 'php8.4-fpm-imscp_tools' ] ], 'only 8.4 restarted';
    is slurp( instance( $root, '8.4' )->confDir . '/.imscp-php-package-version' ), '1:8.4.2-1', '8.4 recorded';
};

subtest 'dpkgPostInvokeTasks: one failing restart does not skip the others' => sub {
    my %pkg = ( '7.4' => '1:7.4.1-1', '8.4' => '1:8.4.1-1' );
    my ( $tp, $root, $svc ) = fresh( packageVersion => sub { $pkg{ $_[0] } } );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    is $tp->apply(), 0;

    $tp = rerun( $tp );
    $pkg{$_} =~ s/\.1-1$/.2-1/ for keys %pkg;
    $svc->{fail}{restart}{'php7.4-fpm-imscp_tools'} = 1;
    @{ $svc->{calls} } = ();
    isnt $tp->dpkgPostInvokeTasks(), 0, 'fails';
    like iMSCP::Debug::getLastError(), qr/php7\.4-fpm-imscp_tools/, 'names the failing service';
    ok grep( { $_->[0] eq 'restart' && $_->[1] eq 'php8.4-fpm-imscp_tools' } @{ $svc->{calls} } ), '8.4 still restarted';
    is slurp( instance( $root, '8.4' )->confDir . '/.imscp-php-package-version' ), '1:8.4.2-1', '8.4 recorded';
};

subtest 'uninstall() removes every tools instance and the caches' => sub {
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    $tp->apply();
    make_path( "$root/etc/php/8.4-chat" );
    is $tp->uninstall(), 0;
    ok !-e instance( $root, '8.4' )->confDir;
    ok !-e instance( $root, '7.4' )->confDir;
    ok !-e "$root/cache/imscp_tools", 'caches gone';
    ok !-e "$root/run/imscp/tools", 'run dir gone';
    ok -d "$root/etc/php/8.4-chat", 'plugin pool untouched';
};

subtest 'one instance failing to stop does not keep the others from starting' => sub {
    my ( $tp, $root, $svc ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    is $tp->apply(), 0;

    $tp = rerun( $tp );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    $svc->{fail}{stop}{'php7.4-fpm-imscp_tools'} = 1;
    @{ $svc->{calls} } = ();
    isnt $tp->apply(), 0, 'apply fails';
    like iMSCP::Debug::getLastError(), qr/php7\.4-fpm-imscp_tools/, 'names the service that failed to stop';
    ok grep( { $_->[0] eq 'start' && $_->[1] eq 'php8.4-fpm-imscp_tools' } @{ $svc->{calls} } ), '8.4 still started';
};

subtest 'a stale instance failing to stop does not keep the kept ones from starting' => sub {
    my ( $tp, $root, $svc ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    is $tp->apply(), 0;

    $tp = rerun( $tp );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $svc->{fail}{stop}{'php7.4-fpm-imscp_tools'} = 1;
    @{ $svc->{calls} } = ();
    isnt $tp->apply(), 0, 'apply fails';
    like iMSCP::Debug::getLastError(), qr/php7\.4-fpm-imscp_tools/, 'names the stale service';
    ok grep( { $_->[0] eq 'start' && $_->[1] eq 'php8.4-fpm-imscp_tools' } @{ $svc->{calls} } ), '8.4 still started';
};

subtest 'session dirs of tools no longer declared are removed; others are left alone' => sub {
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    is $tp->apply(), 0;
    make_path( "$root/web/data/sessions/notatool" );

    $tp = rerun( $tp );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    is $tp->apply(), 0;
    ok -d "$root/web/data/sessions/phpmyadmin", 'declared tool kept';
    ok !-e "$root/web/data/sessions/monstaftp", 'undeclared tool removed';
    ok -d "$root/web/data/sessions/notatool", 'a dir that was never a pool is kept';
};

subtest 'uninstall() removes the tools session dirs' => sub {
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    $tp->addTool( 'monstaftp', { version => '7.4' } );
    is $tp->apply(), 0;
    make_path( "$root/web/data/sessions/notatool" );
    is $tp->uninstall(), 0;
    ok !-e "$root/web/data/sessions/$_", "$_ sessions gone" for qw/ phpmyadmin monstaftp /;
    ok -d "$root/web/data/sessions/notatool", 'other dirs kept';
};

subtest 'cache parents made under a restrictive umask are reachable' => sub {
    my $umask = umask( 077 );
    my ( $tp, $root ) = fresh();
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    my $rs = $tp->apply();
    umask( $umask );
    is $rs, 0;
    my $mode = sub { sprintf( '%04o', ( stat( $_[0] ))[2] & 07777 ) };
    is $mode->( "$root/cache" ), '0755', 'parent 0755';
    is $mode->( "$root/cache/imscp_tools" ), '0755', 'cache root 0755';
    is $mode->( "$root/cache/imscp_tools/phpmyadmin" ), '0700', 'leaf 0700';
};

subtest 'dpkgPostInvokeTasks re-derives the unit before restarting' => sub {
    my %pkg = ( '8.4' => '1:8.4.1-1' );
    my ( $tp, $root, $svc ) = fresh( packageVersion => sub { $pkg{ $_[0] } } );
    $tp->addTool( 'phpmyadmin', { version => '8.4' } );
    is $tp->apply(), 0;

    $tp = rerun( $tp );
    my $distro = "$root/lib/systemd/system/php8.4-fpm.service";
    ( my $changed = slurp( $distro )) =~ s/^(\[Service\]\n)/$1LimitNOFILE=4242\n/m or die 'no [Service]';
    spew( $distro, $changed );
    $pkg{'8.4'} = '1:8.4.2-1';
    is $tp->dpkgPostInvokeTasks(), 0;
    like slurp( instance( $root, '8.4' )->unitPath ), qr/^LimitNOFILE=4242$/m, 'unit rewritten';
};

done_testing();
