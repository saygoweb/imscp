=head1 NAME

 Package::WebFtpClients::MonstaFTP::Handler - i-MSCP MonstaFTP package handler

=cut

# i-MSCP - internet Multi Server Control Panel
# Copyright (C) 2010-2019 Laurent Declercq <l.declercq@nuxwin.com>
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; either
# version 2.1 of the License, or (at your option) any later version.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# Lesser General Public License for more details.
#
# You should have received a copy of the GNU Lesser General Public
# License along with this library; if not, write to the Free Software
# Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301 USA

package Package::WebFtpClients::MonstaFTP::Handler;

use strict;
use warnings;
use File::Spec;
use iMSCP::Cwd '$CWD';
use iMSCP::Debug 'error';
use iMSCP::EventManager;
use iMSCP::File;
use iMSCP::TemplateParser qw/ getBloc replaceBloc process /;
use Package::FrontEnd::ToolsPhp;
use parent 'Common::Object';

# Where Composer puts the MonstaFTP application (saygoweb/Monsta-FTP, the
# open source 1.x line), relative to the control panel root directory.
my $APP_DIR = 'vendor/saygoweb/monsta-ftp';

=head1 DESCRIPTION

 i-MSCP MonstaFTP package handler.

 MonstaFTP 1.x is configured through a single PHP file, config.php, at the
 root of the application. It is generated from src/config.php, with the FTP
 host fixed to the local FTP server so that users cannot point it at another
 host.

=head1 PUBLIC METHODS

=over 4

=item preinstall( )

 Pre-installation tasks

 Return int 0 on success, other on failure

=cut

sub preinstall
{
    my ( $self ) = @_;

    $self->{'events'}->register(
        'afterFrontEndBuildConfFile', \&afterFrontEndBuildConfFile
    );
}

=item install( )

 Installation tasks

 Return int 0 on success, other on failure

=cut

sub install
{
    my ( $self ) = @_;

    local $CWD = $::imscpConfig{'GUI_ROOT_DIR'};

    my $rs = Package::FrontEnd::ToolsPhp->getInstance()->addTool(
        'monstaftp', $self->phpRequirements()
    );
    $rs ||= $self->_buildConfigFile();
    $rs ||= $self->_buildHttpdConfigFile();
}

=item phpRequirements( )

 The PHP this tool runs on, apart from the panel's

 Return hashref

=cut

sub phpRequirements
{
    { version => '7.4' };
}

=item postinstall( )

 Post-installation tasks

 Return int 0 on success, other on failure

=cut

sub postinstall
{
    local $CWD = $::imscpConfig{'GUI_ROOT_DIR'};

    if ( -l "$CWD/public/tools/monstaftp" ) {
        my $rs = iMSCP::File->new(
            filename => "$CWD/public/tools/monstaftp"
        )->delFile();
        return $rs if $rs;
    }

    unless ( symlink(
        File::Spec->abs2rel( "$CWD/$APP_DIR", "$CWD/public/tools" ),
        "$CWD/public/tools/monstaftp"
    ) ) {
        error( sprintf(
            "Couldn't create symlink for the MonstaFTP Web-based FTP client: %s",
            $!
        ));
        return 1;
    }

    0;
}

=item uninstall( )

 Uninstallation tasks

 Return int 0 on success, other on failure

=cut

sub uninstall
{
    local $CWD = $::imscpConfig{'GUI_ROOT_DIR'};

    if ( -l "$CWD/public/tools/monstaftp" ) {
        my $rs = iMSCP::File->new(
            filename => "$CWD/public/tools/monstaftp"
        )->delFile();
        return $rs if $rs;
    }

    if ( -f '/etc/nginx/imscp_monstaftp.conf' ) {
        my $rs = iMSCP::File->new(
            filename => '/etc/nginx/imscp_monstaftp.conf'
        )->delFile();
        return $rs if $rs;
    }

    0;
}

=back

=head1 EVENT LISTENERS

=over 4

=item afterFrontEndBuildConfFile( )

 Event listener that injects Httpd configuration for MonstaFTP into the i-MSCP
 control panel Nginx vhost files

 Return int 0 on success, other on failure

=cut

sub afterFrontEndBuildConfFile
{
    my ( $tplContent, $tplName ) = @_;

    return 0 unless grep ( $_ eq $tplName, qw/
        00_master.nginx 00_master_ssl.nginx
    / );

    ${ $tplContent } = replaceBloc(
        "# SECTION custom BEGIN.\n",
        "# SECTION custom END.\n",
        "    # SECTION custom BEGIN.\n"
            . getBloc(
                "# SECTION custom BEGIN.\n",
                "# SECTION custom END.\n",
                ${ $tplContent }
            )
            . "    include imscp_monstaftp.conf;\n"
            . "    # SECTION custom END.\n",
        ${ $tplContent }
    );

    0;
}

=back

=head1 PRIVATE METHODS

=over 4

=item _init( )

 Initialize instance

 Return Package::WebFtpClients::MonstaFTP::Handler

=cut

sub _init
{
    my ( $self ) = @_;

    $self->{'events'} = iMSCP::EventManager->getInstance();
    $self;
}

=item _buildConfigFile( )

 Build the MonstaFTP configuration file

 Return int 0 on success, other on failure

=cut

sub _buildConfigFile
{
    my ( $self ) = @_;

    local $@;
    my $rs = eval {
        my $data = {
            # Passive mode, except with vsftpd: it can't work on a per-IP
            # basis (IP masquerading).
            FTP_PASSIVE => $::imscpConfig{'FTPD_SERVER'} eq 'vsftpd' ? 0 : 1,
            FTP_SSL     => ::setupGetQuestion( 'SERVICES_SSL_ENABLED' ) eq 'yes'
                ? 1 : 0,
            TMP_DIR     => "$::imscpConfig{'GUI_ROOT_DIR'}/data/tmp"
        };

        my $rs = $self->{'events'}->trigger(
            'onLoadTemplate', 'monstaftp', 'config.php', \my $cfgTpl, $data
        );
        return $rs if $rs;

        unless ( defined $cfgTpl ) {
            $cfgTpl = iMSCP::File->new(
                filename => './vendor/imscp/monsta-ftp/src/config.php'
            )->get();
            return 1 unless defined $cfgTpl;
        }

        my $file = iMSCP::File->new( filename => "./$APP_DIR/config.php" );
        $file->set( process( $data, $cfgTpl ));
        $file->save();
    };
    if ( $@ ) {
        error( $@ );
        $rs = 1;
    }

    $rs;
}

=item _buildHttpdConfigFile( )

 Build httpd configuration file for MonstaFTP

 Return int 0 on success, other on failure

=cut

sub _buildHttpdConfigFile
{
    my $rs = iMSCP::File->new(
        filename => "$CWD/vendor/imscp/monsta-ftp/src/nginx.conf"
    )->copyFile( '/etc/nginx/imscp_monstaftp.conf' );
    return $rs if $rs;

    my $file = iMSCP::File->new(
        filename => '/etc/nginx/imscp_monstaftp.conf'
    );
    return 1 unless defined( my $fileC = $file->getAsRef());

    ${ $fileC } = process( {
        GUI_ROOT_DIR     => $CWD,
        PHP_FASTCGI_PASS => Package::FrontEnd::ToolsPhp->getInstance()->socketFor( 'monstaftp' )
    }, ${ $fileC } );

    $file->save();
}

=back

=head1 AUTHOR

 Laurent Declercq <l.declercq@nuxwin.com>

=cut

1;
__END__
