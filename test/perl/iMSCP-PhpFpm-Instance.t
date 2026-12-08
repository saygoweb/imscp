#!/usr/bin/perl

# iMSCP::PhpFpm::Instance: one extra PHP-FPM master per PHP version.
#
# Runs unprivileged from the repository root:
#
#   prove -Iengine/PerlLib -Iengine/PerlVendor test/perl
#
# Every root the module writes under is pointed at a temporary directory, and
# iMSCP::Service is replaced by a recorder.

use strict;
use warnings;
use FindBin;
use File::Path qw/ make_path /;
use File::Copy qw/ copy /;
use File::Temp qw/ tempdir /;
use Test::More;
use iMSCP::PhpFpm::Instance;

{
    package RecordingService;
    sub new { bless { calls => [], running => {}, systemd => 1 }, shift }
    sub isSystemd { $_[0]{systemd} }
    sub getProvider { $_[0] }
    sub daemonReload { push @{ $_[0]{calls} }, [ 'daemonReload' ]; 0 }
    for my $m ( qw/ start stop restart reload enable disable / ) {
        no strict 'refs';
        *{$m} = sub {
            my ( $self, $name ) = @_;
            push @{ $self->{calls} }, [ $m, $name ];
            $self->{running}{$name} = 1 if $m eq 'start' || $m eq 'restart';
            delete $self->{running}{$name} if $m eq 'stop';
            1;
        };
    }
    sub isRunning { $_[0]{running}{ $_[1] } ? 1 : 0 }
}

my $fixture = "$FindBin::Bin/fixtures/php8.4-fpm.service";

sub slurp { local ( @ARGV, $/ ) = @_; <> }
sub spew { open my $fh, '>', $_[0] or die "$_[0]: $!"; print {$fh} $_[1]; close $fh }

# A fresh sandbox: etc/php, a systemd unit dir, and a distro unit dir holding
# the fixture.
sub sandbox
{
    my $root = tempdir( CLEANUP => 1 );
    make_path( "$root/etc/php/8.4", "$root/etc/systemd/system", "$root/lib/systemd/system" );
    copy( $fixture, "$root/lib/systemd/system/php8.4-fpm.service" ) or die $!;
    my $svc = RecordingService->new();
    my %roots = (
        etcPhpRoot     => "$root/etc/php",
        unitDir        => "$root/etc/systemd/system",
        distroUnitDirs => [ "$root/etc/systemd/system", "$root/lib/systemd/system" ],
        service        => $svc
    );
    ( $root, $svc, \%roots );
}

my %tpl = (
    php_ini  => "date.timezone = {TIMEZONE}\n",
    fpm_conf => "[global]\ninclude = {FPM_DIR}/pool.d/*.conf\n",
);

subtest 'names and paths follow from (version, name)' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    is $i->version, '8.4';
    is $i->name, 'imscp_tools';
    is $i->serviceName, 'php8.4-fpm-imscp_tools';
    is $i->confDir, "$root/etc/php/8.4-imscp_tools";
    is $i->fpmDir, "$root/etc/php/8.4-imscp_tools/fpm";
    is $i->poolDir, "$root/etc/php/8.4-imscp_tools/fpm/pool.d";
    is $i->unitPath, "$root/etc/systemd/system/php8.4-fpm-imscp_tools.service";
};

subtest 'bad version or name is refused' => sub {
    ok !eval { iMSCP::PhpFpm::Instance->new( version => '8', name => 'x' ); 1 }, 'version 8';
    ok !eval { iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'A B' ); 1 }, 'name with space';
    ok !eval { iMSCP::PhpFpm::Instance->new( version => '8.4', name => '../x' ); 1 }, 'name with slash';
};

subtest 'ensure() renders files and derives the unit' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl, vars => { TIMEZONE => 'UTC', FPM_DIR => $i->fpmDir }, rewrite => 1 );

    is slurp( $i->fpmDir . '/php.ini' ), "date.timezone = UTC\n", 'php.ini rendered';
    like slurp( $i->fpmDir . '/php-fpm.conf' ), qr{^include = \Q${\ $i->poolDir }\E/\*\.conf$}m, 'php-fpm.conf rendered';
    ok -d $i->poolDir, 'pool.d exists';

    my $unit = slurp( $i->unitPath );
    unlike $unit, qr/php-fpm-socket-helper/, 'socket helper dropped';
    like $unit, qr/^Description=The PHP 8\.4 FastCGI Process Manager \(imscp_tools\)$/m, 'description names the instance';
    like $unit,
        qr{^ExecStart=/usr/sbin/php-fpm8\.4 --nodaemonize --fpm-config \Q${\ $i->fpmDir }\E/php-fpm\.conf -c \Q${\ $i->fpmDir }\E$}m,
        'ExecStart points at the instance';
    like $unit, qr/^ExecReload=/m, 'other lines kept';
    is_deeply [ grep { $_->[0] eq 'daemonReload' } @{ $svc->{calls} } ], [ [ 'daemonReload' ] ], 'daemon-reload once';
    ok !-e "$root/etc/php/8.4/fpm", 'distribution dir untouched';
};

subtest 'a masked distribution unit is skipped for the real file' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    symlink( '/dev/null', "$root/etc/systemd/system/php8.4-fpm.service" ) or die $!;
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl, vars => { FPM_DIR => $i->fpmDir }, rewrite => 1 );
    like slurp( $i->unitPath ), qr/^ExecStart=.*-c /m, 'derived from /lib copy';
};

subtest 'no distribution unit at all dies clearly' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    unlink "$root/lib/systemd/system/php8.4-fpm.service";
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    ok !eval { $i->ensure( %tpl, rewrite => 1 ); 1 }, 'dies';
    like $@, qr/php8\.4-fpm\.service/, 'names the unit';
};

subtest 'no distribution unit: the message lists the directories searched' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    unlink "$root/lib/systemd/system/php8.4-fpm.service";
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    ok !eval { $i->ensure( %tpl, rewrite => 1 ); 1 }, 'dies';
    like $@, qr/\Q$root\E\/etc\/systemd\/system\b/, 'names /etc/systemd/system';
    like $@, qr/\Q$root\E\/lib\/systemd\/system\b/, 'names /lib/systemd/system';
};

subtest 'PIDFile and RuntimeDirectory* are dropped from the derived unit' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    ( my $unit = slurp( $fixture )) =~ s{^(Type=notify\n)}{$1PIDFile=/run/php/php8.4-fpm.pid\nRuntimeDirectory=php\nRuntimeDirectoryMode=0755\nRuntimeDirectoryPreserve=yes\n}m
        or die 'fixture has no Type=notify line';
    spew( "$root/lib/systemd/system/php8.4-fpm.service", $unit );
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl, rewrite => 1 );
    my $derived = slurp( $i->unitPath );
    unlike $derived, qr/^PIDFile=/m, 'no PIDFile';
    unlike $derived, qr/^RuntimeDirectory/m, 'no RuntimeDirectory, Mode or Preserve';
    like $derived, qr/^Type=notify$/m, 'Type kept';
};

subtest 'a unit without --fpm-config dies' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    spew( "$root/lib/systemd/system/php8.4-fpm.service", "[Service]\nExecStart=/usr/sbin/php-fpm8.4 --nodaemonize\n" );
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    ok !eval { $i->ensure( %tpl, rewrite => 1 ); 1 }, 'dies';
    like $@, qr/--fpm-config/, 'says why';
};

subtest 'not systemd dies' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    $svc->{systemd} = 0;
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    ok !eval { $i->ensure( %tpl, rewrite => 1 ); 1 }, 'dies';
    like $@, qr/systemd/;
};

subtest 'rewrite => 0 keeps hand edits, rewrite => 1 replaces them' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl, vars => { TIMEZONE => 'UTC' }, rewrite => 0 );
    spew( $i->fpmDir . '/php.ini', "hand tuned\n" );
    spew( $i->unitPath, "hand unit\n" );
    $i->ensure( %tpl, vars => { TIMEZONE => 'UTC' }, rewrite => 0 );
    is slurp( $i->fpmDir . '/php.ini' ), "hand tuned\n", 'php.ini kept';
    is slurp( $i->unitPath ), "hand unit\n", 'unit kept';
    $i->ensure( %tpl, vars => { TIMEZONE => 'UTC' }, rewrite => 1 );
    is slurp( $i->fpmDir . '/php.ini' ), "date.timezone = UTC\n", 'php.ini replaced';
    like slurp( $i->unitPath ), qr/^ExecStart=/m, 'unit replaced';
};

subtest 'pools' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl, rewrite => 1 );
    $i->setPool( 'phpmyadmin', "[phpmyadmin]\n" );
    $i->setPool( 'monstaftp', "[monstaftp]\n" );
    is_deeply [ $i->pools ], [ qw/ monstaftp phpmyadmin / ], 'listed sorted';
    is slurp( $i->poolDir . '/phpmyadmin.conf' ), "[phpmyadmin]\n", 'content';
    $i->removePool( 'monstaftp' );
    is_deeply [ $i->pools ], [ 'phpmyadmin' ], 'removed';
    ok eval { $i->removePool( 'absent' ); 1 }, 'removing an absent pool is fine';
    ok !eval { $i->setPool( '../x', '' ); 1 }, 'bad pool name refused';
};

subtest 'service control goes through the service object' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->enable; $i->restart; $i->reload;
    ok $i->isRunning, 'running';
    $i->stop; $i->disable;
    is_deeply [ map { $_->[0] } grep { $_->[0] ne 'daemonReload' } @{ $svc->{calls} } ],
        [ qw/ enable restart reload stop disable / ];
    ok !grep( { defined $_->[1] && $_->[1] ne 'php8.4-fpm-imscp_tools' } @{ $svc->{calls} } ), 'only our service';
};

subtest 'remove() deletes the unit and the directory, nothing else' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl, rewrite => 1 );
    $i->start;
    $i->remove;
    ok !-e $i->unitPath, 'unit gone';
    ok !-e $i->confDir, 'config dir gone';
    ok -d "$root/etc/php/8.4", 'distribution dir still there';
    ok -f "$root/lib/systemd/system/php8.4-fpm.service", 'distribution unit still there';
    ok !$i->isRunning, 'stopped';
};

subtest 'find() lists instances on disk' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    make_path( "$root/etc/php/7.4-imscp_tools", "$root/etc/php/8.4-imscp_tools", "$root/etc/php/8.3-chat" );
    my @found = iMSCP::PhpFpm::Instance->find( name => 'imscp_tools', %{ $roots } );
    is_deeply [ map { $_->version } @found ], [ '7.4', '8.4' ], 'only ours, sorted';
};

subtest 'refreshUnit() re-derives the unit from a changed distribution unit' => sub {
    my ( $root, $svc, $roots ) = sandbox();
    my $i = iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', %{ $roots } );
    $i->ensure( %tpl );
    unlike slurp( $i->unitPath ), qr/^LimitNOFILE=4242$/m, 'not there yet';

    my $distro = "$root/lib/systemd/system/php8.4-fpm.service";
    ( my $changed = slurp( $distro )) =~ s/^(\[Service\]\n)/$1LimitNOFILE=4242\n/m or die 'no [Service]';
    spew( $distro, $changed );
    @{ $svc->{calls} } = ();
    ok $i->refreshUnit(), 'refreshUnit ok';
    like slurp( $i->unitPath ), qr/^LimitNOFILE=4242$/m, 'unit rewritten from the distribution unit';
    like slurp( $i->unitPath ), qr{--fpm-config \Q$root\E/etc/php/8\.4-imscp_tools/fpm/php-fpm\.conf}, 'still derived';
    is_deeply $svc->{calls}, [ [ 'daemonReload' ] ], 'daemon reloaded';

    unlink $distro or die $!;
    ok !eval { $i->refreshUnit(); 1 }, 'dies without a distribution unit';
    $svc->{systemd} = 0;
    spew( $distro, $changed );
    ok !eval { $i->refreshUnit(); 1 }, 'dies when not systemd';
};

done_testing();
