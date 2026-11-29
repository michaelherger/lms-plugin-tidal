#!/usr/bin/perl
use strict;
use warnings;

use Archive::Zip qw(:ERROR_CODES);
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
use File::Find;
use File::Spec;
use FindBin;

my $output_dir = shift @ARGV;
die "Usage: perl tools/build-manual-zip.pl OUTPUT_DIRECTORY\n"
	unless defined $output_dir && !@ARGV && -d $output_dir;

my $root = File::Spec->rel2abs(File::Spec->catdir($FindBin::Bin, '..'));
my $output = File::Spec->catfile($output_dir, 'TIDAL.zip');
my $zip = Archive::Zip->new;
$zip->addDirectory('TIDAL/') or die "Cannot add TIDAL directory to archive\n";
opendir my $root_dir, $root or die "Cannot open $root: $!\n";
my @modules = map { File::Spec->catfile($root, $_) } grep { /\.pm$/ } readdir $root_dir;
closedir $root_dir or die "Cannot close $root: $!\n";
my @files = (
	@modules,
	map { File::Spec->catfile($root, $_) }
		qw(install.xml strings.txt README.md custom-convert.conf custom-types.conf),
);

for my $dir (qw(API Bin HTML Settings)) {
	my $path = File::Spec->catdir($root, $dir);
	die "Missing directory: $path\n" unless -d $path;
	find({ no_chdir => 1, wanted => sub {
		die "Unexpected symbolic link: $File::Find::name\n" if -l $File::Find::name;
		if (-d _) {
			my $relative = File::Spec->abs2rel($File::Find::name, $root);
			$relative =~ s{\\}{/}g;
			$zip->addDirectory("TIDAL/$relative/") or die "Cannot add $relative directory to archive\n";
		}
		push @files, $File::Find::name if -f _;
	} }, $path);
}

for my $file (sort @files) {
	die "Missing file: $file\n" unless -f $file;
	my $relative = File::Spec->abs2rel($file, $root);
	$relative =~ s{\\}{/}g;
	$zip->addFile($file, "TIDAL/$relative") or die "Cannot add $file to archive\n";
}

sysopen my $fh, $output, O_WRONLY | O_CREAT | O_EXCL
	or die "Cannot create $output: $!\n";
binmode $fh;
my $status = $zip->writeToFileHandle($fh);
my $closed = close $fh;
if ($status != AZ_OK || !$closed) {
	unlink $output or warn "Cannot remove incomplete archive $output: $!\n";
	die "Cannot write $output\n";
}
print "Created $output\n";
