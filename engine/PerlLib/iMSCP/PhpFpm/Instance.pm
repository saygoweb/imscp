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

=item refreshUnit( )

 Re-derive the unit from the distribution's, which a package upgrade may have
 changed, write it and reload systemd

=cut

sub refreshUnit
{
    my ( $self ) = @_;

    $self->_service()->isSystemd() or croak( sprintf(
        "The %s PHP-FPM instance can only be built under systemd", $self->serviceName()
    ));

    _write( $self->unitPath(), $self->_deriveUnit(), 1 );
    $self->_service()->getProvider()->daemonReload();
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
        "Couldn't find the %s systemd unit to derive the %s PHP-FPM instance from (looked in %s)",
        $unit, $self->serviceName(), join( ', ', @{ $self->{'distroUnitDirs'} } )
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

        # Type=notify needs no PIDFile, and the distribution's pid file is not
        # ours. A RuntimeDirectory=php here would make systemd delete /run/php
        # when this instance stops, under the distribution's master.
        next if $line =~ /^\s*(?:PIDFile|RuntimeDirectory(?:Mode|Preserve)?)\s*=/;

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
