# Tool PHP versions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use cjp:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task, wave by wave per the Execution Schedule. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run each panel tool (phpMyAdmin, MonstaFTP, Roundcube, RainLoop) in its own PHP-FPM pool on a PHP version the tool declares, apart from the panel's PHP 7.4.

**Architecture:** A core module `iMSCP::PhpFpm::Instance` builds an extra PHP-FPM master per PHP version (`/etc/php/<v>-imscp_tools`, unit `php<v>-fpm-imscp_tools` derived from Debian's). A coordinator `Package::FrontEnd::ToolsPhp` collects each tool's declared version during setup and, on `afterSetupInstallPackages`, builds the instances and one pool per tool. Tool nginx locations pass PHP to their own socket.

**Tech Stack:** Perl 5 (i-MSCP engine), nginx, PHP-FPM, systemd, Test::More.

**Spec:** `docs/superpowers/specs/2026-12-09-tool-php-versions-design.md`

## Global Constraints

- Worktree: `/home/cambell/src/sgw/imscp/.claude/worktrees/tool-php-versions`, branch `feat/tool-php-versions`. Run every command from there.
- Tests live in `test/perl/` (never in `engine/` or `gui/`); run with `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl`. Tests run unprivileged.
- Instance name `imscp_tools`; config dir `/etc/php/<version>-imscp_tools/fpm/`; service `php<version>-fpm-imscp_tools`; unit `/etc/systemd/system/php<version>-fpm-imscp_tools.service`.
- Sockets `/run/imscp/tools/<tool>.sock`; `{PHP_FASTCGI_PASS}` = `unix:/run/imscp/tools/<tool>.sock`.
- Tool names: `phpmyadmin`, `monstaftp`, `roundcube`, `rainloop`. Versions: phpMyAdmin `8.4`; the other three `7.4`.
- Opcache file cache root `/var/cache/php-opcache/imscp_tools/<tool>`; only on PHP >= 8.1, never on 7.4/8.0.
- Tool instances' `php.ini`: the panel template with `opcache.memory_consumption = 128`, `opcache.max_accelerated_files = 20000`.
- Forbidden tool php keys: `user`, `group`, `listen` and anything starting `listen.`, `open_basedir`, `opcache.file_cache`.
- Session dir per tool: `{WEB_DIR}/data/sessions/<tool>` (`0700`, front-end user).
- Never write to `/etc/php/<version>` or the stock `php<version>-fpm` service.
- Code style: match the surrounding engine code (4-space indent, `( $self ) = @_`, POD `=item` per sub). Setup-phase methods return int (0 ok); the core module dies on error.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Load: keep the 1-minute load average below 10 (`cat /proc/loadavg`) before heavy runs.

## Review Focus

1. **Re-running setup** (reconfigure twice): second run must leave the same files/pools and not fail on files it wrote itself — `ensure( rewrite => 1 )` overwrites; pool removal only removes undeclared pools. Test: `apply()` twice in `Package-FrontEnd-ToolsPhp.t`.
2. **A tool moving version** (7.4 → 8.4 between runs): its pool must leave the 7.4 instance, and a 7.4 instance left empty must be removed. Test in Task 3.
3. **Masked distribution unit** (`/etc/systemd/system/php8.4-fpm.service -> /dev/null`, which i-MSCP's setup creates for every non-customer version): derivation must use the real file under `/lib/systemd/system`. Test in Task 1.
4. **dpkg post-invoke outside setup** (no tools declared in that process): must only restart changed instances, never remove pools. Test in Task 3.
5. **A tool's php value containing a newline** (would inject pool directives): refused. Test in Task 3.

## Execution Schedule

| Wave | Tasks | Model | Notes |
|------|-------|-------|-------|
| 1 | Task 1, Task 2 | opus, sonnet | parallel: Task 1 only creates `engine/PerlLib/iMSCP/PhpFpm/Instance.pm` + its test; Task 2 touches `configs/` and `FrontEnd.pm` |
| 2 | Task 3 | opus | needs Instance (T1) and templates + `getPhpFpmTplVars` (T2) |
| CP1 | — | — | base..end of wave 2 — code-review medium + spec check (spec §1, §2, §4) — must finish before wave 3 (wave 3 builds on the coordinator's API) |
| 3 | Task 4, Task 5, Task 6 | sonnet, sonnet, sonnet | parallel: disjoint files (gui/composer-packages; WebmailClients *.pm + the two fork repos; test/ + docker/ci) |
| CP2 | — | — | base..end of wave 3 — code-review medium + spec check (full spec) |
| 4 | Controller | — | prove, dev-stack install with all tools + `test/tools-php-check.sh`, push, PR, CI |

---

### Task 1: Core module `iMSCP::PhpFpm::Instance`

**Files:**
- Create: `engine/PerlLib/iMSCP/PhpFpm/Instance.pm`
- Create: `test/perl/iMSCP-PhpFpm-Instance.t`
- Create: `test/perl/fixtures/php8.4-fpm.service`

**Interfaces:**
- Produces (used by Task 3):
  - `iMSCP::PhpFpm::Instance->new( version => '8.4', name => 'imscp_tools', etcPhpRoot => '/etc/php', unitDir => '/etc/systemd/system', distroUnitDirs => [...], service => $svc )` — all but `version`/`name` optional.
  - `iMSCP::PhpFpm::Instance->find( name => 'imscp_tools', %roots )` → list of instances found on disk (one per `<etcPhpRoot>/<version>-<name>` dir), sorted by version.
  - accessors `version()`, `name()`, `serviceName()`, `confDir()`, `fpmDir()`, `poolDir()`, `unitPath()`
  - `ensure( php_ini => $tpl, fpm_conf => $tpl, vars => \%vars, rewrite => 0|1 )`
  - `setPool( $pool, $content )`, `removePool( $pool )`, `pools()` → sorted list of pool names
  - `start()`, `stop()`, `restart()`, `reload()`, `enable()`, `disable()`, `isRunning()`, `remove()`
  - All die (croak) on error.
  - `service` must provide: `isSystemd()`, `getProvider()->daemonReload()`, `start/stop/restart/reload/enable/disable/isRunning( $name )`. Default: `iMSCP::Service->getInstance()`.

- [ ] **Step 1: Write the fixture** `test/perl/fixtures/php8.4-fpm.service` (Debian trixie's unit, verbatim shape):

```ini
[Unit]
Description=The PHP 8.4 FastCGI Process Manager
Documentation=man:php-fpm8.4(8)
After=network.target

[Service]
Type=notify
ExecStart=/usr/sbin/php-fpm8.4 --nodaemonize --fpm-config /etc/php/8.4/fpm/php-fpm.conf
ExecStartPost=-/usr/lib/php/php-fpm-socket-helper install /run/php/php-fpm.sock /etc/php/8.4/fpm/pool.d/www.conf 84
ExecStopPost=-/usr/lib/php/php-fpm-socket-helper remove /run/php/php-fpm.sock /etc/php/8.4/fpm/pool.d/www.conf 84
ExecReload=/bin/kill -USR2 $MAINPID

[Install]
WantedBy=multi-user.target
```

- [ ] **Step 2: Write the failing test** `test/perl/iMSCP-PhpFpm-Instance.t`:

```perl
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

done_testing();
```

- [ ] **Step 3: Run it to see it fail**

Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl/iMSCP-PhpFpm-Instance.t`
Expected: FAIL — `Can't locate iMSCP/PhpFpm/Instance.pm`.

- [ ] **Step 4: Write the module** `engine/PerlLib/iMSCP/PhpFpm/Instance.pm`:

```perl
=head1 NAME

 iMSCP::PhpFpm::Instance - One extra PHP-FPM master for one PHP version

=cut

# i-MSCP - internet Multi Server Control Panel
# Copyright (C) 2010-2019 by Laurent Declercq <l.declercq@nuxwin.com>
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.

package iMSCP::PhpFpm::Instance;

use strict;
use warnings;
use Carp 'croak';
use File::Path qw/ make_path remove_tree /;
use iMSCP::TemplateParser 'process';

=head1 DESCRIPTION

 An extra PHP-FPM master for one PHP version, beside the one the distribution
 ships: its own configuration in /etc/php/<version>-<name>/fpm, its own systemd
 unit php<version>-fpm-<name>, derived from the distribution's so that whatever
 hardening Debian gives an FPM master comes with it.

 The layout is the one the SGW_PhpVersion plugin uses for its pools. Core's
 Servers::php only stops and masks /etc/php/<version> directories whose name is
 a bare version, so an instance is never touched by it.

 Extensions are not duplicated: -c moves only php.ini, and the scan directory
 is compiled into the binary, so an instance loads what phpenmod enabled for
 its version.

 Every method dies on error.

=head1 PUBLIC METHODS

=over 4

=cut

my @DISTRO_UNIT_DIRS = qw{
    /etc/systemd/system /usr/local/lib/systemd/system /lib/systemd/system
    /usr/lib/systemd/system
};

=item new( version => $version, name => $name [, %roots ] )

 Optional: etcPhpRoot (/etc/php), unitDir (/etc/systemd/system),
 distroUnitDirs (where systemd looks, in order), service (iMSCP::Service).

=cut

sub new
{
    my ( $class, %args ) = @_;

    defined $args{'version'} && $args{'version'} =~ /^\d+\.\d+$/
        or croak( sprintf( "Invalid PHP version: '%s'", $args{'version'} // '' ));
    defined $args{'name'} && $args{'name'} =~ /^[a-z0-9_-]+$/
        or croak( sprintf( "Invalid PHP-FPM instance name: '%s'", $args{'name'} // '' ));

    bless {
        version        => $args{'version'},
        name           => $args{'name'},
        etcPhpRoot     => $args{'etcPhpRoot'} // '/etc/php',
        unitDir        => $args{'unitDir'} // '/etc/systemd/system',
        distroUnitDirs => $args{'distroUnitDirs'} // [ @DISTRO_UNIT_DIRS ],
        service        => $args{'service'}
    }, $class;
}

=item find( name => $name [, %roots ] )

 Return list The instances of that name found on disk, oldest version first

=cut

sub find
{
    my ( $class, %args ) = @_;

    my $root = $args{'etcPhpRoot'} // '/etc/php';
    my $name = $args{'name'} // croak( 'Missing name' );
    my @versions;

    if ( opendir( my $dh, $root ) ) {
        @versions = map { /^(\d+\.\d+)-\Q$name\E$/ ? $1 : () } readdir( $dh );
        closedir( $dh );
    }

    map { $class->new( %args, version => $_ ) }
        sort { _cmpVersion( $a, $b ) } @versions;
}

sub version { $_[0]{'version'} }
sub name { $_[0]{'name'} }
sub serviceName { "php$_[0]{'version'}-fpm-$_[0]{'name'}" }
sub confDir { "$_[0]{'etcPhpRoot'}/$_[0]{'version'}-$_[0]{'name'}" }
sub fpmDir { $_[0]->confDir() . '/fpm' }
sub poolDir { $_[0]->fpmDir() . '/pool.d' }
sub unitPath { "$_[0]{'unitDir'}/" . $_[0]->serviceName() . '.service' }

=item ensure( php_ini => $tpl, fpm_conf => $tpl [, vars => \%vars, rewrite => 0|1 ] )

 Build the instance: directories, php.ini, php-fpm.conf and its unit.

 With rewrite => 0 each file is written only if absent, so hand tuning is
 kept; with rewrite => 1 every file is written every time.

=cut

sub ensure
{
    my ( $self, %args ) = @_;

    defined $args{'php_ini'} or croak( 'Missing php_ini template' );
    defined $args{'fpm_conf'} or croak( 'Missing fpm_conf template' );

    my $vars = $args{'vars'} // {};
    my $rewrite = $args{'rewrite'} ? 1 : 0;

    $self->_service()->isSystemd() or croak( sprintf(
        "The %s PHP-FPM instance can only be built under systemd", $self->serviceName()
    ));

    make_path( $self->poolDir(), { mode => 0755 } );

    _write( $self->fpmDir() . '/php.ini', process( $vars, $args{'php_ini'} ), $rewrite );
    _write( $self->fpmDir() . '/php-fpm.conf', process( $vars, $args{'fpm_conf'} ), $rewrite );

    if ( $rewrite || !-f $self->unitPath() ) {
        _write( $self->unitPath(), $self->_deriveUnit(), 1 );
        $self->_service()->getProvider()->daemonReload();
    }

    1;
}

=item setPool( $pool, $content )

=cut

sub setPool
{
    my ( $self, $pool, $content ) = @_;

    _checkPoolName( $pool );
    _write( $self->poolDir() . "/$pool.conf", $content, 1 );
    1;
}

=item removePool( $pool )

=cut

sub removePool
{
    my ( $self, $pool ) = @_;

    _checkPoolName( $pool );
    my $file = $self->poolDir() . "/$pool.conf";
    !-e $file || unlink( $file ) or croak( sprintf( "Couldn't remove %s: %s", $file, $! ));
    1;
}

=item pools( )

 Return list Pool names, sorted

=cut

sub pools
{
    my ( $self ) = @_;

    opendir( my $dh, $self->poolDir() ) or return ();
    my @pools = sort map { /^([a-z0-9_-]+)\.conf$/ ? $1 : () } readdir( $dh );
    closedir( $dh );
    @pools;
}

sub start { $_[0]->_service()->start( $_[0]->serviceName() ); 1 }
sub stop { $_[0]->_service()->stop( $_[0]->serviceName() ); 1 }
sub restart { $_[0]->_service()->restart( $_[0]->serviceName() ); 1 }
sub reload { $_[0]->_service()->reload( $_[0]->serviceName() ); 1 }
sub disable { $_[0]->_service()->disable( $_[0]->serviceName() ); 1 }
sub isRunning { $_[0]->_service()->isRunning( $_[0]->serviceName() ) ? 1 : 0 }

=item enable( )

 Enable the service. i-MSCP's own enable() unmasks first.

=cut

sub enable { $_[0]->_service()->enable( $_[0]->serviceName() ); 1 }

=item remove( )

 Stop and disable the service, delete its unit and its configuration directory

=cut

sub remove
{
    my ( $self ) = @_;

    my $service = $self->_service();
    $self->stop() if $self->isRunning();
    eval { $self->disable(); } if -e $self->unitPath();

    if ( -e $self->unitPath() ) {
        unlink( $self->unitPath() ) or croak( sprintf(
            "Couldn't remove %s: %s", $self->unitPath(), $!
        ));
        $service->getProvider()->daemonReload() if $service->isSystemd();
    }

    remove_tree( $self->confDir(), { error => \my $errors } );
    croak( sprintf( "Couldn't remove %s", $self->confDir())) if @{ $errors };
    1;
}

=back

=head1 PRIVATE METHODS

=over 4

=item _service( )

=cut

sub _service
{
    my ( $self ) = @_;

    $self->{'service'} //= do {
        require iMSCP::Service;
        iMSCP::Service->getInstance();
    };
}

=item _distroUnit( )

 The distribution's own unit for this version. Only a regular file counts: a
 masked unit is a symlink to /dev/null.

=cut

sub _distroUnit
{
    my ( $self ) = @_;

    my $unit = "php$self->{'version'}-fpm.service";
    for my $dir ( @{ $self->{'distroUnitDirs'} } ) {
        return "$dir/$unit" if -f "$dir/$unit";
    }

    croak( sprintf(
        "Couldn't find the %s systemd unit to derive the %s PHP-FPM instance from",
        $unit, $self->serviceName()
    ));
}

=item _deriveUnit( )

 Return string The instance's unit, derived from the distribution's

=cut

sub _deriveUnit
{
    my ( $self ) = @_;

    my $source = $self->_distroUnit();
    open( my $fh, '<', $source ) or croak( sprintf( "Couldn't read %s: %s", $source, $! ));
    my $template = do { local $/; <$fh> };
    close( $fh );

    my $fpmDir = $self->fpmDir();
    my $unit = '';

    for my $line ( split /^/, $template ) {
        # The socket helper owns the version-generic /run/php/php-fpm.sock; a
        # second master must not fight the distribution's over it.
        next if $line =~ /php-fpm-socket-helper/;

        $line =~ s/^(Description=.*?)\s*$/$1 ($self->{'name'})\n/;

        # --fpm-config moves the master onto the instance's configuration, and
        # -c moves php.ini with it.
        $line =~ s{^(ExecStart=.*?)--fpm-config\s+\S+(.*?)\s*$}
                  {$1--fpm-config $fpmDir/php-fpm.conf$2 -c $fpmDir\n};

        $unit .= $line;
    }

    $unit =~ /^ExecStart=.*--fpm-config \Q$fpmDir\E\/php-fpm\.conf/m or croak( sprintf(
        "Couldn't derive the %s unit from %s: it has no ExecStart line with --fpm-config",
        $self->serviceName(), $source
    ));

    $unit;
}

=item _write( $path, $content, $rewrite )

 Write a file atomically, mode 0644, unless it exists and rewrite is false

=cut

sub _write
{
    my ( $path, $content, $rewrite ) = @_;

    return if -e $path && !$rewrite;

    my $tmp = "$path.imscp-tmp";
    open( my $fh, '>', $tmp ) or croak( sprintf( "Couldn't write %s: %s", $tmp, $! ));
    print {$fh} $content;
    close( $fh ) or croak( sprintf( "Couldn't write %s: %s", $tmp, $! ));
    chmod( 0644, $tmp );
    rename( $tmp, $path ) or croak( sprintf( "Couldn't write %s: %s", $path, $! ));
}

sub _checkPoolName
{
    defined $_[0] && $_[0] =~ /^[a-z0-9_-]+$/
        or croak( sprintf( "Invalid PHP-FPM pool name: '%s'", $_[0] // '' ));
}

sub _cmpVersion
{
    my @a = split /\./, $_[0];
    my @b = split /\./, $_[1];
    $a[0] <=> $b[0] || $a[1] <=> $b[1];
}

=back

=cut

1;
__END__
```

- [ ] **Step 5: Run the test to see it pass**

Run: `prove -v -Iengine/PerlLib -Iengine/PerlVendor test/perl/iMSCP-PhpFpm-Instance.t`
Expected: PASS, all subtests ok. Also run `perl -Iengine/PerlLib -Iengine/PerlVendor -c engine/PerlLib/iMSCP/PhpFpm/Instance.pm` → `syntax OK`.

- [ ] **Step 6: Commit**

```bash
git add engine/PerlLib/iMSCP/PhpFpm/Instance.pm test/perl/iMSCP-PhpFpm-Instance.t test/perl/fixtures/php8.4-fpm.service
git commit -m "engine: iMSCP::PhpFpm::Instance, an extra PHP-FPM master per PHP version

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: FrontEnd templates, nginx fastcgi split, template vars accessor

**Files:**
- Create: `configs/debian/default/frontend/imscp_fastcgi_params.nginx`
- Modify: `configs/debian/default/frontend/imscp_fastcgi.nginx`
- Create: `configs/debian/default/frontend/tools-php-fpm.conf`
- Create: `configs/debian/default/frontend/tools-pool.conf`
- Modify: `configs/debian/default/frontend/install.xml`
- Modify: `configs/debian/default/systemd/imscp_panel.conf` (tmpfiles)
- Modify: `engine/PerlLib/Package/FrontEnd.pm` (`_buildPhpConfig`, `_buildHttpdConfig`, new `getPhpFpmTplVars`)
- Test: `test/perl/Package-FrontEnd-templates.t`

**Interfaces:**
- Produces (used by Task 3):
  - `Package::FrontEnd->getInstance()->getPhpFpmTplVars()` → hashref with exactly the keys `_buildPhpConfig` passes to `php-fpm.conf` today: `CHKROOTKIT_LOG CONF_DIR DOMAIN DISTRO_OPENSSL_CNF DISTRO_CA_BUNDLE FRONTEND_FCGI_CHILDREN FRONTEND_FCGI_MAX_REQUEST FRONTEND_GROUP FRONTEND_USER HOME_DIR MTA_VIRTUAL_MAIL_DIR PEAR_DIR RKHUNTER_LOG TIMEZONE WEB_DIR`.
  - Templates in `$::imscpConfig{'CONF_DIR'}/frontend/`: `tools-php-fpm.conf` (vars: `PHP_VERSION RUN_DIR FPM_DIR`), `tools-pool.conf` (vars: the `getPhpFpmTplVars` keys + `TOOL_NAME SOCKET_PATH SESSION_DIR`).
  - nginx include `/etc/nginx/imscp_fastcgi_params.conf`.

- [ ] **Step 1: Write the failing test** `test/perl/Package-FrontEnd-templates.t` (checks the shipped templates' contract; does not load FrontEnd.pm):

```perl
#!/usr/bin/perl

# The FrontEnd templates the tool PHP pools are built from, and the nginx
# fastcgi split.
#
#   prove -Iengine/PerlLib -Iengine/PerlVendor test/perl

use strict;
use warnings;
use FindBin;
use Test::More;
use iMSCP::TemplateParser 'process';

my $dir = "$FindBin::Bin/../../configs/debian/default/frontend";
sub slurp { local ( @ARGV, $/ ) = @_; <> }

subtest 'imscp_fastcgi.conf = params + the panel upstream' => sub {
    my $params = slurp( "$dir/imscp_fastcgi_params.nginx" );
    my $fastcgi = slurp( "$dir/imscp_fastcgi.nginx" );
    like $params, qr/^fastcgi_param\s+SCRIPT_FILENAME\s+\$request_filename;/m, 'params carry the fastcgi_params';
    like $params, qr/^fastcgi_read_timeout\s+600;/m, 'and the timeout';
    unlike $params, qr/fastcgi_pass/, 'params pass nowhere';
    like $fastcgi, qr/^include\s+imscp_fastcgi_params\.conf;/m, 'imscp_fastcgi includes the params';
    like $fastcgi, qr/^fastcgi_pass\s+imscp_php;/m, 'and passes to the panel';
    unlike $fastcgi, qr/^fastcgi_param/m, 'no duplicated params';
};

my %vars = (
    CHKROOTKIT_LOG => '/var/log/chkrootkit.log', CONF_DIR => '/etc/imscp', DOMAIN => 'panel.test',
    DISTRO_OPENSSL_CNF => '/etc/ssl/openssl.cnf', DISTRO_CA_BUNDLE => '/etc/ssl/certs/ca-certificates.crt',
    FRONTEND_FCGI_CHILDREN => 5, FRONTEND_FCGI_MAX_REQUEST => 1000, FRONTEND_GROUP => 'vu2000',
    FRONTEND_USER => 'vu2000', HOME_DIR => '/var/www/imscp/gui', MTA_VIRTUAL_MAIL_DIR => '/var/mail/virtual',
    PEAR_DIR => '/usr/share/php', RKHUNTER_LOG => '/var/log/rkhunter.log', TIMEZONE => 'UTC',
    WEB_DIR => '/var/www/imscp/gui',
    TOOL_NAME => 'phpmyadmin', SOCKET_PATH => '/run/imscp/tools/phpmyadmin.sock',
    SESSION_DIR => '/var/www/imscp/gui/data/sessions/phpmyadmin'
);

subtest 'tools-pool.conf renders every placeholder' => sub {
    my $pool = process( \%vars, slurp( "$dir/tools-pool.conf" ));
    unlike $pool, qr/\{[A-Z_]+\}/, 'no placeholder left';
    like $pool, qr/^\[phpmyadmin\]$/m, 'pool named after the tool';
    like $pool, qr{^listen = /run/imscp/tools/phpmyadmin\.sock$}m, 'own socket';
    like $pool, qr/^user = vu2000$/m, 'front-end user';
    like $pool, qr/^listen\.mode = 0660$/m, 'socket mode as the panel';
    like $pool, qr/^pm = ondemand$/m, 'ondemand';
    like $pool, qr/^pm\.max_children = 5$/m;
    like $pool, qr/^pm\.process_idle_timeout = 60s$/m;
    like $pool, qr{^php_value\[session\.save_path\] = /var/www/imscp/gui/data/sessions/phpmyadmin$}m, 'own session dir';
    like $pool, qr{^php_admin_value\[open_basedir\] = /var/www/imscp/gui/:}m, 'panel open_basedir';
    unlike $pool, qr/opcache\.file_cache/, 'file cache is added by the coordinator, not the template';
};

subtest 'tools-php-fpm.conf' => sub {
    my $conf = process(
        { PHP_VERSION => '8.4', RUN_DIR => '/run/imscp/tools', FPM_DIR => '/etc/php/8.4-imscp_tools/fpm' },
        slurp( "$dir/tools-php-fpm.conf" )
    );
    unlike $conf, qr/\{[A-Z_]+\}/, 'no placeholder left';
    like $conf, qr{^pid = /run/imscp/tools/php8\.4-fpm\.pid$}m;
    like $conf, qr{^error_log = /var/log/php8\.4-fpm-imscp_tools\.log$}m;
    like $conf, qr{^include = /etc/php/8\.4-imscp_tools/fpm/pool\.d/\*\.conf$}m;
};

subtest 'php.ini carries the opcache lines the coordinator tunes' => sub {
    my $ini = slurp( "$dir/php.ini" );
    like $ini, qr/^opcache\.memory_consumption = \d+$/m;
    like $ini, qr/^opcache\.max_accelerated_files = \d+$/m;
};

subtest 'install.xml ships the new templates' => sub {
    my $xml = slurp( "$dir/install.xml" );
    like $xml, qr{\Q<copy_config>\E\$\{SYSTEM_CONF\}/frontend/imscp_fastcgi_params\.nginx<}, 'params';
    like $xml, qr{\Q<copy_config>\E\$\{SYSTEM_CONF\}/frontend/tools-php-fpm\.conf<}, 'tools-php-fpm.conf';
    like $xml, qr{\Q<copy_config>\E\$\{SYSTEM_CONF\}/frontend/tools-pool\.conf<}, 'tools-pool.conf';
};

subtest 'tmpfiles creates /run/imscp/tools' => sub {
    like slurp( "$FindBin::Bin/../../configs/debian/default/systemd/imscp_panel.conf" ),
        qr{^\s*d\s+/run/imscp/tools\s+0755\s+root\s+root\s}m;
};

done_testing();
```

- [ ] **Step 2: Run it to see it fail**

Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl/Package-FrontEnd-templates.t`
Expected: FAIL (missing `imscp_fastcgi_params.nginx` etc.).

- [ ] **Step 3: Split the fastcgi file.** Create `configs/debian/default/frontend/imscp_fastcgi_params.nginx` holding the current `imscp_fastcgi.nginx` content (keep its header comment lines) **minus** the `fastcgi_pass imscp_php;` line. Then replace `imscp_fastcgi.nginx` with:

```nginx
# nginx(1) configuration file - auto-generated by i-MSCP
#     DO NOT EDIT THIS FILE BY HAND -- YOUR CHANGES WILL BE OVERWRITTEN

include imscp_fastcgi_params.conf;
fastcgi_pass imscp_php;
```

(Check the existing header comment of `imscp_fastcgi.nginx` first and reuse it verbatim in both files.)

- [ ] **Step 4: Create `configs/debian/default/frontend/tools-php-fpm.conf`:**

```ini
; PHP-FPM master for the i-MSCP tools on PHP {PHP_VERSION} - auto-generated by i-MSCP
;     DO NOT EDIT THIS FILE BY HAND -- YOUR CHANGES WILL BE OVERWRITTEN

[global]
pid = {RUN_DIR}/php{PHP_VERSION}-fpm.pid
error_log = /var/log/php{PHP_VERSION}-fpm-imscp_tools.log
syslog.ident = php{PHP_VERSION}-fpm-imscp_tools
log_level = error
emergency_restart_threshold = 10
emergency_restart_interval = 1m
process_control_timeout = 60s
process.max = 0

include = {FPM_DIR}/pool.d/*.conf
```

- [ ] **Step 5: Create `configs/debian/default/frontend/tools-pool.conf`.** Copy the `[imscp_panel]` pool section of `configs/debian/default/frontend/php-fpm.conf` and change only what is listed here: section name `[{TOOL_NAME}]`; `listen = {SOCKET_PATH}`; `pm = ondemand`, add `pm.process_idle_timeout = 60s` after `pm.max_children`; `security.limit_extensions = .php`; `php_value[session.save_path] = {SESSION_DIR}`. Result:

```ini
; PHP-FPM pool for the {TOOL_NAME} i-MSCP tool - auto-generated by i-MSCP
;     DO NOT EDIT THIS FILE BY HAND -- YOUR CHANGES WILL BE OVERWRITTEN

[{TOOL_NAME}]
user = {FRONTEND_USER}
group = {FRONTEND_GROUP}
listen = {SOCKET_PATH}
listen.owner = {FRONTEND_USER}
listen.group = {FRONTEND_GROUP}
listen.mode = 0660
pm = ondemand
pm.max_children = {FRONTEND_FCGI_CHILDREN}
pm.process_idle_timeout = 60s
pm.max_requests = {FRONTEND_FCGI_MAX_REQUEST}
chdir = /
security.limit_extensions = .php
env[TMPDIR] = {WEB_DIR}/data/tmp
php_admin_value[open_basedir] = {HOME_DIR}/:{CONF_DIR}/:{PEAR_DIR}/:{MTA_VIRTUAL_MAIL_DIR}/:{DISTRO_OPENSSL_CNF}:{DISTRO_CA_BUNDLE}:{RKHUNTER_LOG}:{CHKROOTKIT_LOG}:/proc/:/bin/df:/bin/mount:/dev/random:/dev/urandom
php_value[max_execution_time] = 120
php_value[max_input_time] = 600
php_value[memory_limit] = 256M
php_value[error_reporting] = E_ALL & ~E_STRICT & ~E_NOTICE & ~E_WARNING & ~E_DEPRECATED
php_flag[display_errors] = On
php_value[include_path] = .:{WEB_DIR}/include/:{PEAR_DIR}
php_value[upload_tmp_dir] = {WEB_DIR}/data/uploads
php_value[post_max_size] = 192M
php_value[upload_max_filesize] = 256M
php_value[max_file_uploads] = 20
php_flag[allow_url_fopen] = On
php_value[date.timezone] = {TIMEZONE}
php_value[sendmail_path] = /usr/sbin/sendmail -t -i -f webmaster@{DOMAIN}
php_value[session.save_path] = {SESSION_DIR}
php_value[soap.wsdl_cache_dir] = {WEB_DIR}/data/cache
```

Before finalising, diff the `[imscp_panel]` section of `php-fpm.conf` against this: every directive there not listed as changed above must appear here identically (if the panel template has lines the plan's copy missed, add them).

- [ ] **Step 6: `install.xml`** — add, keeping alphabetical order with the existing lines:

```xml
    <copy_config>${SYSTEM_CONF}/frontend/imscp_fastcgi_params.nginx</copy_config>
    <copy_config>${SYSTEM_CONF}/frontend/tools-php-fpm.conf</copy_config>
    <copy_config>${SYSTEM_CONF}/frontend/tools-pool.conf</copy_config>
```

- [ ] **Step 7: tmpfiles** — append to `configs/debian/default/systemd/imscp_panel.conf`:

```
    d /run/imscp/tools 0755 root     root     -   -
```

- [ ] **Step 8: `FrontEnd.pm`.**
  (a) Add `getPhpFpmTplVars()` (public, POD `=item getPhpFpmTplVars( )`, placed after `buildConfFile`) returning the hashref `_buildPhpConfig` builds today for `php-fpm.conf`, and make `_buildPhpConfig` use it:

```perl
=item getPhpFpmTplVars( )

 The template variables of the panel's PHP-FPM pool, which the tools' pools
 share

 Return hashref

=cut

sub getPhpFpmTplVars
{
    my ( $self ) = @_;

    my $user = $::imscpConfig{'SYSTEM_USER_PREFIX'}
        . $::imscpConfig{'SYSTEM_USER_MIN_UID'};

    {
        CHKROOTKIT_LOG            => $::imscpConfig{'CHKROOTKIT_LOG'},
        CONF_DIR                  => $::imscpConfig{'CONF_DIR'},
        DOMAIN                    => ::setupGetQuestion( 'BASE_SERVER_VHOST' ),
        DISTRO_OPENSSL_CNF        => $::imscpConfig{'DISTRO_OPENSSL_CNF'},
        DISTRO_CA_BUNDLE          => $::imscpConfig{'DISTRO_CA_BUNDLE'},
        FRONTEND_FCGI_CHILDREN    => $self->{'config'}->{'PHP_FPM_MAX_CHILDREN'},
        FRONTEND_FCGI_MAX_REQUEST => $self->{'config'}->{'PHP_FPM_MAX_REQUESTS'},
        FRONTEND_GROUP            => $user,
        FRONTEND_USER             => $user,
        HOME_DIR                  => $::imscpConfig{'GUI_ROOT_DIR'},
        MTA_VIRTUAL_MAIL_DIR      => Servers::mta->factory()->{'config'}->{'MTA_VIRTUAL_MAIL_DIR'},
        PEAR_DIR                  => $self->{'config'}->{'PHP_PEAR_DIR'},
        RKHUNTER_LOG              => $::imscpConfig{'RKHUNTER_LOG'},
        TIMEZONE                  => ::setupGetQuestion( 'TIMEZONE' ),
        WEB_DIR                   => $::imscpConfig{'GUI_ROOT_DIR'}
    };
}
```

  and in `_buildPhpConfig` replace the `$user`/`$group` locals and the inline hash with `$self->getPhpFpmTplVars()`.
  (b) In `_buildHttpdConfig`, right before the existing `imscp_fastcgi.nginx` build, add the same call for the params file:

```perl
    $rs = $self->buildConfFile( "$self->{'cfgDir'}/imscp_fastcgi_params.nginx", {}, {
        destination => "$self->{'config'}->{'HTTPD_CONF_DIR'}/imscp_fastcgi_params.conf",
        user        => $::imscpConfig{'ROOT_USER'},
        group       => $::imscpConfig{'ROOT_GROUP'},
        mode        => 0644
    } );
    return $rs if $rs;
```

  (match the options the existing `imscp_fastcgi.nginx` call passes — read it and copy them).
  (c) In `_deconfigureHTTPD`, wherever `imscp_fastcgi.conf` is removed, remove `imscp_fastcgi_params.conf` too (read the sub; if it removes files by list, add to the list).

- [ ] **Step 9: Run the tests and a syntax check**

Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl/Package-FrontEnd-templates.t` → PASS
Run: `perl -Iengine/PerlLib -Iengine/PerlVendor -c engine/PerlLib/Package/FrontEnd.pm` → `syntax OK` (if it fails only on missing CPAN modules not in PerlVendor, note it and verify with `perl -c` on a stub instead; do not leave a real syntax error).

- [ ] **Step 10: Commit**

```bash
git add configs/debian/default/frontend configs/debian/default/systemd/imscp_panel.conf engine/PerlLib/Package/FrontEnd.pm test/perl/Package-FrontEnd-templates.t
git commit -m "frontEnd: templates for tool PHP pools; split the fastcgi params from the panel's upstream

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Coordinator `Package::FrontEnd::ToolsPhp` and its FrontEnd wiring

**Files:**
- Create: `engine/PerlLib/Package/FrontEnd/ToolsPhp.pm`
- Modify: `engine/PerlLib/Package/FrontEnd.pm` (`registerSetupListeners`, `dpkgPostInvokeTasks`, `uninstall`)
- Test: `test/perl/Package-FrontEnd-ToolsPhp.t`

**Interfaces:**
- Consumes: Task 1 `iMSCP::PhpFpm::Instance` (all of it); Task 2 `getPhpFpmTplVars()`, templates `php.ini`, `tools-php-fpm.conf`, `tools-pool.conf` in `cfgDir`.
- Produces (used by Tasks 4, 5):
  - `Package::FrontEnd::ToolsPhp->getInstance()->addTool( $tool, \%req )` → int (0 ok; 1 after `error()`). `%req = ( version => '8.4', php_values => {...}, php_admin_values => {...} )`, the two hashes optional.
  - `Package::FrontEnd::ToolsPhp->getInstance()->socketFor( $tool )` → `'unix:/run/imscp/tools/<tool>.sock'`.
  - `apply()`, `dpkgPostInvokeTasks()`, `uninstall()` → int.

- [ ] **Step 1: Write the failing test** `test/perl/Package-FrontEnd-ToolsPhp.t`:

```perl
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
    sub new { bless { calls => [], running => {} }, shift }
    sub isSystemd { 1 }
    sub getProvider { $_[0] }
    sub daemonReload { 0 }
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

sub instance { iMSCP::PhpFpm::Instance->new( version => $_[1], name => 'imscp_tools', etcPhpRoot => "$_[0]/etc/php" ) }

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

    my %restarted = map { $_->[1] => 1 } grep { $_->[0] eq 'restart' } @{ $svc->{calls} };
    ok $restarted{'php8.4-fpm-imscp_tools'} && $restarted{'php7.4-fpm-imscp_tools'}, 'both restarted';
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
    isnt $tp->addTool( 'x', { version => '8.4', php_values => { user => 'root' } } ), 0, 'user';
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

done_testing();
```

Note: `iMSCP::Debug::getLastError()` — check `engine/PerlLib/iMSCP/Debug.pm` for the accessor that returns the last error message (it may be `getLastError` or `getMessageByType('error')`); use whichever exists, consistently, in the test.

- [ ] **Step 2: Run it to see it fail**

Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl/Package-FrontEnd-ToolsPhp.t`
Expected: FAIL — `Can't locate Package/FrontEnd/ToolsPhp.pm`.

- [ ] **Step 3: Write `engine/PerlLib/Package/FrontEnd/ToolsPhp.pm`:**

```perl
=head1 NAME

 Package::FrontEnd::ToolsPhp - Run the panel's tools on their own PHP versions

=cut

# (same GPL header as engine/PerlLib/Package/FrontEnd.pm)

package Package::FrontEnd::ToolsPhp;

use strict;
use warnings;
use Carp 'croak';
use File::Path qw/ make_path remove_tree /;
use iMSCP::Debug qw/ debug error /;
use iMSCP::PhpFpm::Instance;
use iMSCP::TemplateParser 'process';
use parent 'Common::SingletonClass';

=head1 DESCRIPTION

 Each tool installed beside the panel (phpMyAdmin, MonstaFTP, Roundcube,
 RainLoop, ...) declares the PHP version it needs from its Handler's install()
 through addTool(). Once every package's install() has run, apply() builds one
 'imscp_tools' PHP-FPM instance per declared version, with one pool per tool,
 and removes whatever is left over from earlier runs. The panel keeps its own
 imscp_panel master.

=head1 PUBLIC METHODS

=over 4

=cut

my $NAME = 'imscp_tools';
my $RECORD = '.imscp-php-package-version';

=item addTool( $tool, \%requirements )

 Declare a tool for this setup run

 %requirements: version (e.g. '8.4'), and optionally php_values and
 php_admin_values (hashrefs of php.ini directive => value).

 Return int 0 on success, other on failure

=cut

sub addTool
{
    my ( $self, $tool, $req ) = @_;

    local $@;
    eval {
        defined $tool && $tool =~ /^[a-z0-9_-]+$/
            or die( sprintf( "invalid tool name '%s'\n", $tool // '' ));
        ref $req eq 'HASH' or die( "requirements must be a hash\n" );
        defined $req->{'version'} && $req->{'version'} =~ /^\d+\.\d+$/
            or die( sprintf( "invalid PHP version '%s'\n", $req->{'version'} // '' ));

        for my $kind ( qw/ php_values php_admin_values / ) {
            my $values = $req->{$kind} // {};
            ref $values eq 'HASH' or die( "$kind must be a hash\n" );
            for my $key ( sort keys %{ $values } ) {
                $key =~ /^[A-Za-z0-9_.]+$/ or die( sprintf( "invalid %s key '%s'\n", $kind, $key ));
                die( sprintf( "%s may not set '%s'\n", $kind, $key ))
                    if $key =~ /^(?:user|group|listen|listen\..*|open_basedir|opcache\.file_cache)$/i;
                my $value = $values->{$key};
                defined $value && !ref $value && $value !~ /[\r\n\0]/
                    or die( sprintf( "invalid %s value for '%s'\n", $kind, $key ));
            }
        }
    };
    if ( $@ ) {
        chomp( my $why = $@ );
        error( sprintf( "The '%s' tool's PHP requirements are invalid: %s", $tool // '', $why ));
        return 1;
    }

    $self->{'tools'}->{$tool} = {
        version          => $req->{'version'},
        php_values       => { %{ $req->{'php_values'} // {} } },
        php_admin_values => { %{ $req->{'php_admin_values'} // {} } }
    };
    0;
}

=item socketFor( $tool )

 Return string The fastcgi_pass target of a tool's pool

=cut

sub socketFor
{
    my ( $self, $tool ) = @_;

    'unix:/run/imscp/tools/' . $tool . '.sock';
}

=item apply( )

 Build the instances and pools for the tools declared in this run, remove the
 others, empty the tools' opcache file caches and restart the instances

 Return int 0 on success, other on failure

=cut

sub apply
{
    my ( $self ) = @_;

    local $@;
    eval { $self->_apply(); };
    if ( $@ ) {
        error( $@ );
        return 1;
    }
    0;
}

=item dpkgPostInvokeTasks( )

 Restart every tools instance whose PHP package changed since it was last
 started. Runs outside setup: nothing is declared, nothing is removed.

 Return int 0 on success, other on failure

=cut

sub dpkgPostInvokeTasks
{
    my ( $self ) = @_;

    local $@;
    eval {
        for my $instance ( $self->_find()) {
            my $installed = $self->{'packageVersion'}->( $instance->version()) // '';
            next if $installed eq ( _read( $instance->confDir() . "/$RECORD" ) // '' );

            debug( sprintf( "Restarting %s: PHP package changed", $instance->serviceName()));
            $self->_emptyCache( $_ ) for $instance->pools();
            $instance->restart();
            _spew( $instance->confDir() . "/$RECORD", $installed );
        }
    };
    if ( $@ ) {
        error( $@ );
        return 1;
    }
    0;
}

=item uninstall( )

 Remove every tools instance, the tools' file caches and the runtime directory

 Return int 0 on success, other on failure

=cut

sub uninstall
{
    my ( $self ) = @_;

    local $@;
    eval {
        $_->remove() for $self->_find();
        remove_tree( $self->{'cacheRoot'}, $self->{'runDir'} );
    };
    if ( $@ ) {
        error( $@ );
        return 1;
    }
    0;
}

=back

=head1 PRIVATE METHODS

=over 4

=item _init( )

 Defaults for everything a test may point elsewhere

=cut

sub _init
{
    my ( $self ) = @_;

    $self->{'tools'} = {};
    $self->{'etcPhpRoot'} //= '/etc/php';
    $self->{'unitDir'} //= '/etc/systemd/system';
    $self->{'sbinDir'} //= '/usr/sbin';
    $self->{'runDir'} //= '/run/imscp/tools';
    $self->{'cacheRoot'} //= '/var/cache/php-opcache/imscp_tools';
    $self->{'cfgDir'} //= "$::imscpConfig{'CONF_DIR'}/frontend";
    $self->{'chown'} //= \&_chown;
    $self->{'packageVersion'} //= \&_packageVersion;
    $self;
}

sub _instanceArgs
{
    my ( $self ) = @_;

    (
        name       => $NAME,
        etcPhpRoot => $self->{'etcPhpRoot'},
        unitDir    => $self->{'unitDir'},
        ( $self->{'distroUnitDirs'} ? ( distroUnitDirs => $self->{'distroUnitDirs'} ) : () ),
        ( $self->{'service'} ? ( service => $self->{'service'} ) : () )
    );
}

sub _find { iMSCP::PhpFpm::Instance->find( $_[0]->_instanceArgs()) }

sub _instance
{
    my ( $self, $version ) = @_;
    iMSCP::PhpFpm::Instance->new( $self->_instanceArgs(), version => $version );
}

sub _tplVars
{
    my ( $self ) = @_;

    $self->{'tplVars'} //= do {
        require Package::FrontEnd;
        Package::FrontEnd->getInstance()->getPhpFpmTplVars();
    };
}

=item _apply( )

 See apply(). Dies on error.

=cut

sub _apply
{
    my ( $self ) = @_;

    my $tools = $self->{'tools'};
    my %byVersion;
    push @{ $byVersion{ $tools->{$_}->{'version'} } }, $_ for sort keys %{ $tools };

    for my $version ( sort keys %byVersion ) {
        -x "$self->{'sbinDir'}/php-fpm$version" or die( sprintf(
            "The %s tool needs PHP %s, which is not installed (no %s/php-fpm%s)\n",
            join( ', ', @{ $byVersion{$version} } ), $version, $self->{'sbinDir'}, $version
        ));
    }

    my $vars = $self->_tplVars();
    my $user = $vars->{'FRONTEND_USER'};
    my $group = $vars->{'FRONTEND_GROUP'};
    my $phpIni = _toolsPhpIni( _read( "$self->{'cfgDir'}/php.ini" ) // die( "Couldn't read $self->{'cfgDir'}/php.ini\n" ));
    my $fpmConf = _read( "$self->{'cfgDir'}/tools-php-fpm.conf" ) // die( "Couldn't read $self->{'cfgDir'}/tools-php-fpm.conf\n" );
    my $poolTpl = _read( "$self->{'cfgDir'}/tools-pool.conf" ) // die( "Couldn't read $self->{'cfgDir'}/tools-pool.conf\n" );

    make_path( $self->{'runDir'}, { mode => 0755 } );

    my @kept;
    for my $version ( sort keys %byVersion ) {
        my $instance = $self->_instance( $version );
        $instance->ensure(
            php_ini  => $phpIni,
            fpm_conf => $fpmConf,
            vars     => { PHP_VERSION => $version, RUN_DIR => $self->{'runDir'}, FPM_DIR => $instance->fpmDir() },
            rewrite  => 1
        );

        my %wanted = map { $_ => 1 } @{ $byVersion{$version} };
        for my $tool ( @{ $byVersion{$version} } ) {
            my $sessionDir = "$vars->{'WEB_DIR'}/data/sessions/$tool";
            make_path( $sessionDir, { mode => 0700 } );
            $self->{'chown'}->( $user, $group, $sessionDir );

            $instance->setPool( $tool, $self->_renderPool( $tool, $version, $poolTpl, $vars, $sessionDir ));

            if ( _fileCache( $version ) ) {
                make_path( "$self->{'cacheRoot'}/$tool", { mode => 0700 } );
                $self->{'chown'}->( $user, $group, "$self->{'cacheRoot'}/$tool" );
                $self->_emptyCache( $tool );
            } else {
                remove_tree( "$self->{'cacheRoot'}/$tool" );
            }
        }

        $instance->removePool( $_ ) for grep { !$wanted{$_} } $instance->pools();
        push @kept, $instance;
    }

    # Instances of versions no tool asked for this run.
    for my $instance ( $self->_find()) {
        next if $byVersion{ $instance->version() };
        debug( sprintf( "Removing %s: no tool uses PHP %s any more", $instance->serviceName(), $instance->version()));
        $instance->remove();
    }

    # Caches of tools no longer declared.
    if ( opendir( my $dh, $self->{'cacheRoot'} ) ) {
        for my $dir ( grep { /^[a-z0-9_-]+$/ && !$tools->{$_} } readdir( $dh ) ) {
            remove_tree( "$self->{'cacheRoot'}/$dir" );
        }
        closedir( $dh );
    }

    for my $instance ( @kept ) {
        $instance->enable();
        $instance->restart();
        _spew( $instance->confDir() . "/$RECORD", $self->{'packageVersion'}->( $instance->version()) // '' );
    }

    1;
}

=item _renderPool( $tool, $version, $tpl, \%vars, $sessionDir )

 Return string The tool's pool file

=cut

sub _renderPool
{
    my ( $self, $tool, $version, $tpl, $vars, $sessionDir ) = @_;

    my $pool = process(
        {
            %{ $vars },
            TOOL_NAME   => $tool,
            SOCKET_PATH => "$self->{'runDir'}/$tool.sock",
            SESSION_DIR => $sessionDir
        },
        $tpl
    );
    $pool .= "\n" unless $pool =~ /\n\z/;

    $pool .= "php_admin_value[opcache.file_cache] = $self->{'cacheRoot'}/$tool\n"
        if _fileCache( $version );

    my $t = $self->{'tools'}->{$tool};
    $pool .= "php_value[$_] = $t->{'php_values'}->{$_}\n" for sort keys %{ $t->{'php_values'} };
    $pool .= "php_admin_value[$_] = $t->{'php_admin_values'}->{$_}\n" for sort keys %{ $t->{'php_admin_values'} };
    $pool;
}

=item _emptyCache( $tool )

 Empty a tool's opcache file cache, keeping the directory

=cut

sub _emptyCache
{
    my ( $self, $tool ) = @_;

    my $dir = "$self->{'cacheRoot'}/$tool";
    opendir( my $dh, $dir ) or return;
    my @entries = grep { $_ ne '.' && $_ ne '..' } readdir( $dh );
    closedir( $dh );
    remove_tree( map { "$dir/$_" } @entries );
}

=item _toolsPhpIni( $template )

 The panel's php.ini, with opcache sized for several tools

=cut

sub _toolsPhpIni
{
    my ( $ini ) = @_;

    $ini =~ s/^opcache\.memory_consumption\s*=.*$/opcache.memory_consumption = 128/m
        or die( "php.ini template has no opcache.memory_consumption line\n" );
    $ini =~ s/^opcache\.max_accelerated_files\s*=.*$/opcache.max_accelerated_files = 20000/m
        or die( "php.ini template has no opcache.max_accelerated_files line\n" );
    $ini;
}

=item _fileCache( $version )

 Whether a version gets the opcache file cache: 8.1 and later. 7.4 and 8.0
 segfault once shared memory is full and a file cache is set.

=cut

sub _fileCache
{
    my ( $major, $minor ) = split /\./, $_[0];
    $major > 8 || ( $major == 8 && $minor >= 1 );
}

sub _chown
{
    my ( $user, $group, $path ) = @_;

    my $uid = getpwnam( $user ) // die( "Unknown user $user\n" );
    my $gid = getgrnam( $group ) // die( "Unknown group $group\n" );
    chown( $uid, $gid, $path ) or die( "Couldn't chown $path: $!\n" );
}

sub _packageVersion
{
    my ( $version ) = @_;

    my $out = `dpkg-query -W -f '\${Version}' php$version-fpm 2>/dev/null`;
    $? == 0 ? $out : undef;
}

sub _read
{
    open( my $fh, '<', $_[0] ) or return undef;
    local $/;
    my $content = <$fh>;
    close( $fh );
    $content;
}

sub _spew
{
    open( my $fh, '>', $_[0] ) or die( "Couldn't write $_[0]: $!\n" );
    print {$fh} $_[1];
    close( $fh ) or die( "Couldn't write $_[0]: $!\n" );
}

=back

=cut

1;
__END__
```

Note: in the "moves version" test, `uninstall` is not involved: the 7.4 instance is removed by `_apply`'s "versions no tool asked for" loop because, in that run, only 8.4 is declared. Confirm the test also covers a version that still has a declared tool keeping its instance (the main `apply()` subtest does).

- [ ] **Step 4: Run the test to see it pass**

Run: `prove -v -Iengine/PerlLib -Iengine/PerlVendor test/perl/Package-FrontEnd-ToolsPhp.t`
Expected: PASS. Fix the module (not the test's intent) until it does. If `Common::SingletonClass` or `iMSCP::Debug` need globals (`%::imscpConfig`) at load time, set `$::imscpConfig{'CONF_DIR'} = '/etc/imscp'` in a `BEGIN` block at the top of the test.

- [ ] **Step 5: Wire it into `FrontEnd.pm`.**
  (a) `use Package::FrontEnd::ToolsPhp;` with the other `use` lines.
  (b) In `registerSetupListeners`, add after the existing registrations:

```perl
    # Every package's install() has run, so every tool has declared its PHP.
    $rs ||= $events->register( 'afterSetupInstallPackages', sub {
        Package::FrontEnd::ToolsPhp->getInstance()->apply();
    } );
```

  (c) `dpkgPostInvokeTasks`: rename the current body into `_dpkgPostInvokePanel` (private, POD `=item _dpkgPostInvokePanel( )` under PRIVATE METHODS) and make the public one:

```perl
sub dpkgPostInvokeTasks
{
    my ( $self ) = @_;

    my $rs = $self->_dpkgPostInvokePanel();
    $rs ||= Package::FrontEnd::ToolsPhp->getInstance()->dpkgPostInvokeTasks();
}
```

  (d) `uninstall`: insert `$rs ||= Package::FrontEnd::ToolsPhp->getInstance()->uninstall();` before `_deconfigurePHP()`.

- [ ] **Step 6: Syntax check and all tests**

Run: `perl -Iengine/PerlLib -Iengine/PerlVendor -c engine/PerlLib/Package/FrontEnd/ToolsPhp.pm` → `syntax OK`
Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl` → all PASS.

- [ ] **Step 7: Commit**

```bash
git add engine/PerlLib/Package/FrontEnd/ToolsPhp.pm engine/PerlLib/Package/FrontEnd.pm test/perl/Package-FrontEnd-ToolsPhp.t
git commit -m "frontEnd: build the tools' PHP-FPM instances and pools from what each tool declares

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: phpMyAdmin (8.4) and MonstaFTP (7.4) on their own pools

**Files:**
- Modify: `gui/composer-packages/phpmyadmin/src/Handler.pm`, `gui/composer-packages/phpmyadmin/src/nginx.conf`, `gui/composer-packages/phpmyadmin/composer.json`
- Modify: `gui/composer-packages/monsta-ftp/src/Handler.pm`, `gui/composer-packages/monsta-ftp/src/nginx.conf`, `gui/composer-packages/monsta-ftp/composer.json`
- Test: `test/perl/tools-nginx.t`

**Interfaces:**
- Consumes: `Package::FrontEnd::ToolsPhp->getInstance()->addTool( $tool, \%req )`, `->socketFor( $tool )` (Task 3); nginx include `imscp_fastcgi_params.conf` (Task 2).

- [ ] **Step 1: Write the failing test** `test/perl/tools-nginx.t`:

```perl
#!/usr/bin/perl

# Each in-tree tool passes PHP to its own pool, and declares its PHP version.
#
#   prove -Iengine/PerlLib -Iengine/PerlVendor test/perl

use strict;
use warnings;
use FindBin;
use Test::More;
use iMSCP::TemplateParser 'process';

my $pkgs = "$FindBin::Bin/../../gui/composer-packages";
sub slurp { local ( @ARGV, $/ ) = @_; <> }

for my $case (
    [ 'phpmyadmin', 'phpmyadmin', '8.4' ],
    [ 'monsta-ftp', 'monstaftp',  '7.4' ],
) {
    my ( $dir, $tool, $version ) = @{ $case };
    subtest $dir => sub {
        my $nginx = process(
            { GUI_ROOT_DIR => '/var/www/imscp/gui', PHP_FASTCGI_PASS => "unix:/run/imscp/tools/$tool.sock" },
            slurp( "$pkgs/$dir/src/nginx.conf" )
        );
        unlike $nginx, qr/imscp_fastcgi\.conf/, 'no longer on the panel pool';
        like $nginx, qr/include imscp_fastcgi_params\.conf;/, 'fastcgi params';
        like $nginx, qr{fastcgi_pass unix:/run/imscp/tools/\Q$tool\E\.sock;}, 'own socket';

        my $handler = slurp( "$pkgs/$dir/src/Handler.pm" );
        like $handler, qr/sub phpRequirements\b/, 'declares its PHP';
        like $handler, qr/version\s*=>\s*'\Q$version\E'/, "PHP $version";
        like $handler, qr/addTool\(\s*'\Q$tool\E'/, 'registers with the coordinator';
        like $handler, qr/PHP_FASTCGI_PASS\s*=>/, 'renders the socket into nginx.conf';

        my $composer = slurp( "$pkgs/$dir/composer.json" );
        unlike $composer, qr/"php"\s*:/, 'no php requirement';
        like $composer, qr/"version"\s*:\s*"2\.1\.0"/, 'version bumped';
    };
}

done_testing();
```

- [ ] **Step 2: Run it to see it fail**

Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl/tools-nginx.t` → FAIL.

- [ ] **Step 3: phpMyAdmin.**
  - `nginx.conf`: replace `include imscp_fastcgi.conf;` with
    ```nginx
            include imscp_fastcgi_params.conf;
            fastcgi_pass {PHP_FASTCGI_PASS};
    ```
  - `Handler.pm`: add `use Package::FrontEnd::ToolsPhp;`; add a public sub with POD after `install`'s POD block:
    ```perl
    =item phpRequirements( )

     The PHP this tool runs on, apart from the panel's

     Return hashref

    =cut

    sub phpRequirements
    {
        { version => '8.4' };
    }
    ```
    In `install()`, first line after `local $CWD`:
    ```perl
        my $rs = Package::FrontEnd::ToolsPhp->getInstance()->addTool(
            'phpmyadmin', $self->phpRequirements()
        );
        $rs ||= $self->_buildConfigFiles();
    ```
    (replacing the existing `my $rs ||= $self->_buildConfigFiles();`). In `_buildHttpdConfigFile`, the `process(...)` call becomes:
    ```perl
        ${ $fileC } = process( {
            GUI_ROOT_DIR     => $CWD,
            PHP_FASTCGI_PASS => Package::FrontEnd::ToolsPhp->getInstance()->socketFor( 'phpmyadmin' )
        }, ${ $fileC } );
    ```
  - `composer.json`: delete the `"php": "^7.2.5",` line; `"version": "2.0.0"` → `"2.1.0"`.

- [ ] **Step 4: MonstaFTP.** Same three edits in `gui/composer-packages/monsta-ftp/`: tool name `monstaftp`, `version => '7.4'`; `install()` becomes
  ```perl
      my $rs = Package::FrontEnd::ToolsPhp->getInstance()->addTool(
          'monstaftp', $self->phpRequirements()
      );
      $rs ||= $self->_buildConfigFile();
      $rs ||= $self->_buildHttpdConfigFile();
  ```
  and its `process(...)` gains `PHP_FASTCGI_PASS => Package::FrontEnd::ToolsPhp->getInstance()->socketFor( 'monstaftp' )`.

- [ ] **Step 5: Run the tests**

Run: `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl` → all PASS.
Run: `perl -Iengine/PerlLib -Iengine/PerlVendor -c gui/composer-packages/phpmyadmin/src/Handler.pm` and the same for monsta-ftp → `syntax OK` (if a CPAN dep like `Scalar::Defer` is missing locally, say so in the report; don't stub it into the repo).

- [ ] **Step 6: Commit**

```bash
git add gui/composer-packages/phpmyadmin gui/composer-packages/monsta-ftp test/perl/tools-nginx.t
git commit -m "phpMyAdmin on PHP 8.4 and MonstaFTP on PHP 7.4, each in its own pool

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: Roundcube and RainLoop (fork branches + constraints)

**Files:**
- In a scratch clone of `saygoweb/roundcube`, new branch `1.3.x-sgw-tools-php` from `1.3.x-sgw`: `src/Handler.pm`, `src/nginx.conf`, `composer.json`
- In a scratch clone of `saygoweb/rainloop`, new branch `tools-php` from tag `1.0.2`: `src/Handler.pm`, `src/nginx.conf`, `composer.json`
- Modify (this repo): `engine/PerlLib/Package/WebmailClients/Roundcube/Roundcube.pm:50-51`, `engine/PerlLib/Package/WebmailClients/RainLoop/RainLoop.pm:48-49`

**Interfaces:**
- Consumes: `addTool`, `socketFor` (Task 3); `imscp_fastcgi_params.conf` (Task 2).

- [ ] **Step 1: Clone into the scratchpad** (not inside the worktree):

```bash
S=/tmp/claude-1000/s/496183184555/scratchpad/forks; mkdir -p $S && cd $S
git clone -q git@github.com:saygoweb/roundcube.git && git -C roundcube checkout -q -b 1.3.x-sgw-tools-php origin/1.3.x-sgw
git clone -q git@github.com:saygoweb/rainloop.git && git -C rainloop checkout -q -b tools-php 1.0.2
```

- [ ] **Step 2: In each fork** (Roundcube: tool `roundcube`; RainLoop: tool `rainloop`; both `version => '7.4'`):
  - `src/nginx.conf`: `include imscp_fastcgi.conf;` → `include imscp_fastcgi_params.conf;` + `fastcgi_pass {PHP_FASTCGI_PASS};` (same indentation).
  - `src/Handler.pm`: `use Package::FrontEnd::ToolsPhp;`; add `phpRequirements` (POD + `{ version => '7.4' }`); first thing in `install()` after its `local $CWD` (read the sub; keep its existing steps): `my $rs = Package::FrontEnd::ToolsPhp->getInstance()->addTool( '<tool>', $self->phpRequirements() );` chaining the existing steps with `$rs ||=`; in `_buildHttpdConfigFile` add `PHP_FASTCGI_PASS => Package::FrontEnd::ToolsPhp->getInstance()->socketFor( '<tool>' )` to the `process( { GUI_ROOT_DIR => $CWD }, ...)` hash.
  - `composer.json`: remove the `"php": "^7.3",` line.
  - `perl -I<worktree>/engine/PerlLib -I<worktree>/engine/PerlVendor -c src/Handler.pm` (report missing CPAN deps rather than stub them).
  - Commit with message `Run on its own PHP pool (i-MSCP tool PHP versions)` + the Co-Authored-By trailer, and push: `git push -u origin 1.3.x-sgw-tools-php` / `git push -u origin tools-php`.

- [ ] **Step 3: Constraints in this repo.**
  - `Roundcube.pm`: `? 'dev-1.3.x-sgw' : 'dev-1.3.x-sgw';` → `? 'dev-1.3.x-sgw-tools-php' : 'dev-1.3.x-sgw-tools-php';`, and update the comment above it to say the branch carries the tool-PHP changes.
  - `RainLoop.pm`: `? 'dev-dev' : '^1.0';` → `? 'dev-tools-php' : 'dev-tools-php';` with a one-line comment: the `tools-php` branch of saygoweb/rainloop carries the tool-PHP changes on top of 1.0.2; tag it once this is merged.
  - `perl -c` both files.

- [ ] **Step 4: Commit (this repo)**

```bash
git add engine/PerlLib/Package/WebmailClients/Roundcube/Roundcube.pm engine/PerlLib/Package/WebmailClients/RainLoop/RainLoop.pm
git commit -m "Roundcube and RainLoop: install the fork branches that run on their own PHP pool

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

Report the two fork branch URLs and commit SHAs.

---

### Task 6: Install-time checks (`test/tools-php-check.sh`) and the CI smoke test

**Files:**
- Create: `test/tools-php-check.sh` (mode 0755)
- Modify: `docker/ci/smoke-test.sh`

- [ ] **Step 1: Write `test/tools-php-check.sh`** — runs as root inside an installed i-MSCP; exits non-zero with a message on the first failure. Read `docker/ci/lib.sh` for the house style of `log`/`die` and reuse those two function definitions inline.

```bash
#!/usr/bin/env bash
#
# Check the tools' PHP pools on an installed i-MSCP. Run as root on the server:
#
#   test/tools-php-check.sh
#
# For each tool whose nginx file is present: its pool's socket exists, is served
# by the PHP version the tool declares, and its URL answers through nginx
# without a 502. The panel's own socket serves only the panel.

set -euo pipefail

log() { printf '\n\033[36m==>\033[0m %s\n' "$*"; }
die() { printf '%s: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }

conf() { sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" /etc/imscp/imscp.conf | head -1; }
HOST=$(conf BASE_SERVER_VHOST)
PORT=$(conf BASE_SERVER_VHOST_HTTP_PORT)
[ -n "$HOST" ] && [ -n "$PORT" ] || die "can't read the panel host/port from /etc/imscp/imscp.conf"

# tool  nginx file                 PHP   URL
TOOLS="
phpmyadmin /etc/nginx/imscp_pma.conf        8.4 /phpmyadmin/
monstaftp  /etc/nginx/imscp_monstaftp.conf  7.4 /monstaftp/
roundcube  /etc/nginx/imscp_roundcube.conf  7.4 /roundcube/
rainloop   /etc/nginx/imscp_rainloop.conf   7.4 /rainloop/
"

checked=0
while read -r tool file version url; do
    [ -n "$tool" ] || continue
    [ -f "$file" ] || { log "$tool not installed, skipped"; continue; }

    grep -q "fastcgi_pass unix:/run/imscp/tools/$tool.sock;" "$file" \
        || die "$file does not pass to /run/imscp/tools/$tool.sock"

    unit="php$version-fpm-imscp_tools"
    systemctl is-active --quiet "$unit" || die "$unit is not running"

    sock="/run/imscp/tools/$tool.sock"
    [ -S "$sock" ] || die "$sock is missing"

    pid=$(ss -xlpn | awk -v s="$sock" '$5 == s { print }' | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
    [ -n "$pid" ] || die "nothing listens on $sock"
    exe=$(readlink "/proc/$pid/exe")
    [ "$exe" = "/usr/sbin/php-fpm$version" ] || die "$sock is served by $exe, not php-fpm$version"

    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $HOST" "http://127.0.0.1:$PORT$url")
    case "$code" in
        5??) die "$url answered $code" ;;
        000) die "$url did not answer" ;;
    esac

    log "$tool: PHP $version, $sock, $url -> $code"
    checked=$((checked + 1))
done <<< "$TOOLS"

pools=$(sed -n 's/^\[\(.*\)\]$/\1/p' /usr/local/etc/imscp_panel/php-fpm.conf | grep -v '^global$' || true)
[ "$pools" = "imscp_panel" ] || die "the panel's master has pools other than imscp_panel: $pools"

log "tools checked: $checked"
```

Verify the config key names `BASE_SERVER_VHOST` and `BASE_SERVER_VHOST_HTTP_PORT` exist in `configs/debian/imscp.conf` or wherever `imscp.conf` is generated (`grep -rn BASE_SERVER_VHOST_HTTP_PORT configs engine | head`); and the nginx file names (`imscp_pma.conf`, `imscp_monstaftp.conf`, `imscp_roundcube.conf`, `imscp_rainloop.conf`) and URL paths against each tool's `nginx.conf`/`Handler.pm` (Roundcube's and RainLoop's are in their forks: `gh api repos/saygoweb/<fork>/contents/src/nginx.conf`). Fix the table if any differ. Run `bash -n test/tools-php-check.sh` and `shellcheck test/tools-php-check.sh` if installed.

- [ ] **Step 2: CI smoke test.** The CI image installs no tools. Add to `docker/ci/smoke-test.sh`, after the `services up` log line:

```bash
# No tool is installed in the CI image, so no tools PHP-FPM instance may exist.
if docker exec "$CONTAINER" sh -c 'ls -d /etc/php/*-imscp_tools 2>/dev/null' | grep -q .; then
    die "a tools PHP-FPM instance exists although no tool is installed"
fi
docker exec "$CONTAINER" test -f /etc/nginx/imscp_fastcgi_params.conf \
    || die "/etc/nginx/imscp_fastcgi_params.conf is missing"
log "no tools PHP-FPM instance; fastcgi params in place"
```

Run `bash -n docker/ci/smoke-test.sh`.

- [ ] **Step 3: Commit**

```bash
chmod 0755 test/tools-php-check.sh
git add test/tools-php-check.sh docker/ci/smoke-test.sh
git commit -m "test: check the tools' PHP pools on an installed server; CI smoke checks none exist without tools

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Wave 4 (controller): verify on a dev stack, push, PR

- [ ] `prove -Iengine/PerlLib -Iengine/PerlVendor test/perl` — all PASS.
- [ ] Check load (`cat /proc/loadavg` < 10). Bring up a dev stack from this worktree with all four tools (see `docker/README.md`; env `IMSCP_SQL_ADMIN_TOOL_PACKAGES=PhpMyAdmin IMSCP_WEB_FTP_CLIENT_PACKAGES=MonstaFTP IMSCP_WEB_MAIL_CLIENT_PACKAGES=Roundcube,RainLoop` — check `docker/preseed.pl` for the exact list syntax), install, then run `test/tools-php-check.sh` inside it; run `imscp-reconfigure` a second time and re-run the check; run `test/panel-sweep.sh`.
- [ ] `apt install --reinstall php8.4-fpm` inside the stack; confirm `php8.4-fpm-imscp_tools` restarted (`systemctl show -p ActiveEnterTimestamp`).
- [ ] Push `feat/tool-php-versions`, open the PR (body: summary, the two fork branches, what was verified, follow-up: tag the fork branches after merge; net2ftp spec next).
- [ ] Watch CI.
