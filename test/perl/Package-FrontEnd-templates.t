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
    like $fastcgi, qr/^fastcgi_pass\s+imscp_php;\n(?:.*\n)*?# SECTION custom BEGIN\.\n# SECTION custom END\.\n/m,
        'imscp_fastcgi keeps its custom section, after the fastcgi_pass';
    like $params, qr/^# SECTION custom BEGIN\.\n# SECTION custom END\.$/m, 'params have one too';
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
    like $conf, qr{^error_log = syslog$}m, 'logs to syslog: nothing to rotate';
    like $conf, qr{^syslog\.ident = php8\.4-fpm-imscp_tools$}m;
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
