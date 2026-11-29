#!/usr/bin/perl
use strict;
use warnings;

use Archive::Zip qw(:ERROR_CODES);
use Cwd qw(realpath);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $dir = realpath(tempdir(CLEANUP => 1));
my $builder = File::Spec->catfile($FindBin::Bin, 'build-manual-zip.pl');
is(system($^X, $builder, $dir), 0, 'manual package builds');
my $zip = Archive::Zip->new;
is($zip->read(File::Spec->catfile($dir, 'TIDAL.zip')), AZ_OK, 'archive can be read');
my @names = $zip->memberNames;
ok(@names && !grep(!m{^TIDAL/}, @names), 'every archive entry is inside TIDAL');
ok($zip->memberNamed('TIDAL/'), 'archive has an explicit plugin directory entry');
ok($zip->memberNamed('TIDAL/install.xml'), 'plugin manifest is inside TIDAL');
ok($zip->memberNamed('TIDAL/API/Auth.pm'), 'authentication module is inside TIDAL');
ok($zip->memberNamed('TIDAL/Bin/mpd-to-flac'), 'converter is included');
ok($zip->memberNamed('TIDAL/DASH.pm'), 'converter timeline module is included');
ok($zip->memberNamed('TIDAL/custom-convert.conf'), 'conversion configuration is included');
ok($zip->memberNamed('TIDAL/custom-types.conf'), 'type configuration is included');
my ($manifest_version) = $zip->memberNamed('TIDAL/install.xml')->contents =~ m{<version>([^<]+)</version>};
my ($module_version) = $zip->memberNamed('TIDAL/Plugin.pm')->contents =~ /our \$VERSION = '([^']+)'/;
ok(defined $manifest_version && defined $module_version && $manifest_version eq $module_version,
	'plugin module and manifest versions match');

my $plugins = File::Spec->catdir($dir, 'Plugins');
make_path(File::Spec->catdir($plugins, 'API'));
my $other_auth = File::Spec->catfile($plugins, 'API', 'Auth.pm');
open my $fh, '>', $other_auth or die "Cannot create test file: $!";
print {$fh} "unrelated plugin\n";
close $fh or die "Cannot close test file: $!";
is($zip->extractTree('', "$plugins/"), AZ_OK, 'archive extracts into Plugins');
open $fh, '<', $other_auth or die "Cannot read test file: $!";
is(<$fh>, "unrelated plugin\n", 'unrelated API/Auth.pm is unchanged');
close $fh;
ok(-f File::Spec->catfile($plugins, 'TIDAL', 'install.xml'), 'manifest lands in plugin directory');
ok(-f File::Spec->catfile($plugins, 'TIDAL', 'API', 'Auth.pm'), 'authentication module lands in plugin directory');
ok(-x File::Spec->catfile($plugins, 'TIDAL', 'Bin', 'mpd-to-flac'), 'converter remains executable');

my $installed = File::Spec->catdir($dir, 'installed', 'Plugins', 'TIDAL');
make_path($installed);
is($zip->extractTree('TIDAL/', "$installed/"), AZ_OK, 'LMS installer extracts the plugin prefix');
ok(-f File::Spec->catfile($installed, 'install.xml'), 'LMS installer places manifest in plugin directory');
ok(-f File::Spec->catfile($installed, 'Plugin.pm'), 'LMS installer places module in plugin directory');
ok(!-e File::Spec->catfile($installed, 'TIDAL', 'install.xml'), 'LMS installer does not nest the plugin directory');

my $spaced = File::Spec->catdir($dir, 'source tree with spaces');
make_path($spaced);
is($zip->extractTree('', "$spaced/"), AZ_OK, 'source fixture extracts into a path with spaces');
my $fixture_root = File::Spec->catdir($spaced, 'TIDAL');
make_path(File::Spec->catdir($fixture_root, 'tools'));
my $fixture_builder = File::Spec->catfile($fixture_root, 'tools', 'build-manual-zip.pl');
copy($builder, $fixture_builder) or die "Cannot copy builder: $!";
my $spaced_output = File::Spec->catdir($dir, 'output with spaces');
make_path($spaced_output);
is(system($^X, $fixture_builder, $spaced_output), 0, 'manual package builds from a path with spaces');
my $spaced_zip = Archive::Zip->new;
is($spaced_zip->read(File::Spec->catfile($spaced_output, 'TIDAL.zip')), AZ_OK, 'package from spaced path can be read');
ok($spaced_zip->memberNamed('TIDAL/DASH.pm'), 'package from spaced path includes top-level modules');

done_testing();
