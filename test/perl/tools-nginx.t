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
