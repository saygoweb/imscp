=head1 NAME

 Package::FrontEnd::ToolsPhp - Run the panel's tools on their own PHP versions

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

package Package::FrontEnd::ToolsPhp;

use strict;
use warnings;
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
 started. Runs outside setup: nothing is declared, nothing is removed. An
 instance whose PHP version is no longer installed is left to the next setup
 run; one that fails to restart does not keep the others from restarting.

 Return int 0 on success, other on failure

=cut

sub dpkgPostInvokeTasks
{
    my ( $self ) = @_;

    my $rs = 0;
    for my $instance ( $self->_find()) {
        unless ( -x "$self->{'sbinDir'}/php-fpm" . $instance->version() ) {
            debug( sprintf(
                "Skipping %s: PHP %s is not installed any more", $instance->serviceName(), $instance->version()
            ));
            next;
        }

        local $@;
        eval {
            my $installed = $self->{'packageVersion'}->( $instance->version()) // '';
            if ( $installed ne ( _read( $instance->confDir() . "/$RECORD" ) // '' ) ) {
                debug( sprintf( "Restarting %s: PHP package changed", $instance->serviceName()));
                $self->_emptyCache( $_ ) for $instance->pools();
                $instance->refreshUnit();
                $instance->restart();
                _spew( $instance->confDir() . "/$RECORD", $installed );
            }
        };
        if ( $@ ) {
            error( sprintf( "Couldn't restart %s: %s", $instance->serviceName(), $@ ));
            $rs = 1;
        }
    }

    $rs;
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
        my $sessionsDir = $self->_sessionsDir();
        for my $instance ( $self->_find()) {
            my @pools = $instance->pools();
            $instance->remove();
            remove_tree( map { "$sessionsDir/$_" } @pools );
        }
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

# The tools' session dirs: WEB_DIR is GUI_ROOT_DIR. Not through _tplVars(),
# which needs the setup dialog, so that uninstall() can run without it.
sub _sessionsDir
{
    my ( $self ) = @_;

    my $webDir = $self->{'tplVars'} ? $self->{'tplVars'}->{'WEB_DIR'} : $::imscpConfig{'GUI_ROOT_DIR'};
    defined $webDir && length $webDir or die( "Couldn't determine the panel's root directory\n" );
    "$webDir/data/sessions";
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

    # The root and its parents must stay reachable by the front-end user; only
    # each tool's leaf is private.
    for my $dir ( make_path( $self->{'cacheRoot'}, { mode => 0755 } ), $self->{'cacheRoot'} ) {
        chmod( 0755, $dir ) or die( "Couldn't chmod $dir: $!\n" );
    }

    # Pools of the tools instances before this run: only their session dirs
    # are this coordinator's to remove.
    my %oldPools = map { map { $_ => 1 } $_->pools() } $self->_find();

    my @kept;
    for my $version ( sort keys %byVersion ) {
        my $instance = $self->_instance( $version );
        local $@;
        eval {
            $instance->ensure(
                php_ini  => $phpIni,
                fpm_conf => $fpmConf,
                vars     => {
                    %{ $vars },
                    PHP_VERSION => $version,
                    RUN_DIR     => $self->{'runDir'},
                    FPM_DIR     => $instance->fpmDir()
                },
                rewrite  => 1
            );
            1;
        } or die( sprintf( "The %s tool needs PHP %s: %s", join( ', ', @{ $byVersion{$version} } ), $version, $@ ));

        my %wanted = map { $_ => 1 } @{ $byVersion{$version} };
        for my $tool ( @{ $byVersion{$version} } ) {
            my $sessionDir = $self->_sessionsDir() . "/$tool";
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

    # Stop every running instance, kept and stale, before starting any: a tool
    # that moved version has its socket path served by the old master until it
    # stops, and FPM unlinks its listen sockets on shutdown, so stopping the old
    # master after starting the new one would take the new socket with it.
    # One that fails to stop does not keep the others from starting.
    my @failed;
    for my $instance ( $self->_find()) {
        local $@;
        eval {
            $instance->stop() if $instance->isRunning();
            1;
        } or do {
            chomp( my $why = $@ );
            push @failed, sprintf( "%s (stop): %s", $instance->serviceName(), $why );
        };
    }

    # Instances of versions no tool asked for this run.
    for my $instance ( $self->_find()) {
        next if $byVersion{ $instance->version() };
        debug( sprintf( "Removing %s: no tool uses PHP %s any more", $instance->serviceName(), $instance->version()));
        local $@;
        eval {
            $instance->remove();
            1;
        } or do {
            chomp( my $why = $@ );
            push @failed, sprintf( "%s (remove): %s", $instance->serviceName(), $why );
        };
    }

    # Caches and session dirs of tools no longer declared.
    if ( opendir( my $dh, $self->{'cacheRoot'} ) ) {
        for my $dir ( grep { /^[a-z0-9_-]+$/ && !$tools->{$_} } readdir( $dh ) ) {
            remove_tree( "$self->{'cacheRoot'}/$dir" );
        }
        closedir( $dh );
    }
    remove_tree( map { $self->_sessionsDir() . "/$_" } grep { !$tools->{$_} } sort keys %oldPools );

    # Start each kept instance; one that fails does not keep the others down.
    # The package version is recorded only for an instance that started, so
    # dpkgPostInvokeTasks() tries again for the others.
    for my $instance ( @kept ) {
        my $record = $instance->confDir() . "/$RECORD";
        local $@;
        eval {
            !-e $record || unlink( $record ) or die( "Couldn't remove $record: $!\n" );
            $instance->enable();
            $instance->start();
            _spew( $record, $self->{'packageVersion'}->( $instance->version()) // '' );
            1;
        } or do {
            chomp( my $why = $@ );
            push @failed, sprintf( "%s: %s", $instance->serviceName(), $why );
        };
    }

    die( sprintf( "Couldn't stop or start the tools PHP-FPM instances:\n%s\n", join( "\n", @failed ))) if @failed;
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

    # The panel's never revalidates; a tool's file cache would then never see
    # an edited file, even across a restart.
    $ini =~ s/^opcache\.validate_timestamps\s*=.*$/opcache.validate_timestamps = 1/m
        or die( "php.ini template has no opcache.validate_timestamps line\n" );
    $ini =~ s/^;?opcache\.revalidate_freq\s*=.*$/opcache.revalidate_freq = 60/m
        or die( "php.ini template has no opcache.revalidate_freq line\n" );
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
