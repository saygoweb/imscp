#!/usr/bin/perl

# Package::FrontEnd::dpkgPostInvokeTasks runs the tools step even when the
# panel step fails.
#
#   prove -Iengine/PerlLib -Iengine/PerlVendor test/perl
#
# Package::FrontEnd needs modules a test host may lack, so the sub's source is
# taken from the file and compiled into a stub package.

use strict;
use warnings;
use FindBin;
use Test::More;

my $file = "$FindBin::Bin/../../engine/PerlLib/Package/FrontEnd.pm";
my $source = do { local ( @ARGV, $/ ) = $file; <> };
my ( $sub ) = $source =~ /^(sub dpkgPostInvokeTasks\n\{\n.*?^\})/ms
    or BAIL_OUT( "no dpkgPostInvokeTasks in $file" );

my ( %ran, %rs );
{
    package Package::FrontEnd::ToolsPhp;
    sub getInstance { bless {}, shift }
    sub dpkgPostInvokeTasks { $ran{tools}++; $rs{tools} }
}
{
    package StubFrontEnd;
    sub _dpkgPostInvokePanel { $ran{panel}++; $rs{panel} }
}
eval "package StubFrontEnd; $sub; 1" or BAIL_OUT( $@ );

for my $case ( [ 0, 0, 0 ], [ 1, 0, 1 ], [ 0, 1, 1 ], [ 1, 1, 1 ] ) {
    my ( $panel, $tools, $want ) = @{ $case };
    %ran = ();
    %rs = ( panel => $panel, tools => $tools );
    my $got = StubFrontEnd->dpkgPostInvokeTasks();
    ok $ran{panel} && $ran{tools}, "panel rs $panel, tools rs $tools: both steps ran";
    is !!$got, !!$want, "panel rs $panel, tools rs $tools: result";
}

done_testing();
