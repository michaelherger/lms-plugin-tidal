#!/usr/bin/perl
use strict;
use warnings;

use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3;
use Symbol qw(gensym);
use Test::More;
use URI::file;

my $dir = tempdir(CLEANUP => 1);
my $lib = File::Spec->catdir($dir, 'lib', 'HTTP');
make_path($lib);

sub write_file {
	my ($path, $contents) = @_;
	open my $fh, '>:raw', $path or die "open $path: $!";
	print {$fh} $contents or die "write $path: $!";
	close $fh or die "close $path: $!";
}

# The subprocess loads this HTTP client instead of accessing the network.
write_file(File::Spec->catfile($lib, 'Tiny.pm'), <<'MOCK');
package HTTP::Tiny;
use strict;
use warnings;
sub new { bless {}, shift }
sub get {
	my ($self, $url) = @_;
	return { success => 0, status => 404 } unless $url =~ m{^https://fixture/([a-z0-9]+)$};
	my $path = "$ENV{TIDAL_TEST_FIXTURES}/$1";
	open my $fh, '<:raw', $path or return { success => 0, status => 404 };
	local $/;
	return { success => 1, content => <$fh> };
}
1;
MOCK

sub box {
	my ($type, $body) = @_;
	return pack('N', 8 + length($body)) . $type . $body;
}

my $metadata = pack('C', 0) . substr(pack('N', 34), 1) . ('S' x 34);
my $dfla = box('dfLa', pack('N', 0) . $metadata);
my $init = box('ftyp', 'isom') . box('moov', box('trak', box('mdia',
	box('minf', box('stbl', box('stsd', pack('NN', 0, 1) . box('fLaC', $dfla)))))));
write_file(File::Spec->catfile($dir, 'init'), $init);
write_file(File::Spec->catfile($dir, 'segment1'), box('moof', '') . box('mdat', 'frame1'));
write_file(File::Spec->catfile($dir, 'segment2'), box('moof', '') . box('mdat', 'frame2'));
my $manifest = File::Spec->catfile($dir, 'manifest.mpd');
write_file($manifest, '<MPD><SegmentTemplate timescale="1" startNumber="1" '
	. 'initialization="https://fixture/init" media="https://fixture/segment$Number$">'
	. '<SegmentTimeline><S d="1" r="1"/></SegmentTimeline></SegmentTemplate></MPD>');

sub convert_manifest {
	my ($manifest_path, @args) = @_;
	local $ENV{PERL5LIB} = File::Spec->catdir($dir, 'lib');
	local $ENV{TIDAL_TEST_FIXTURES} = $dir;
	my $err = gensym;
	my $pid = open3(undef, my $out, $err, $^X,
		File::Spec->catfile($FindBin::Bin, '..', 'Bin', 'mpd-to-flac'), $manifest_path, @args);
	binmode $out;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub convert { convert_manifest($manifest, @_) }

my ($status, $out, $error) = convert();
is($status, 0, 'converter runs with nested FLAC init');
my $last_metadata = $metadata;
substr($last_metadata, 0, 1) = chr(ord(substr($last_metadata, 0, 1)) | 0x80);
is($out, 'fLaC' . $last_metadata . 'frame1frame2',
	'output has a final STREAMINFO block followed by both segments');

my $spaced_dir = File::Spec->catdir($dir, 'cache with spaces');
make_path($spaced_dir);
my $spaced_manifest = File::Spec->catfile($spaced_dir, 'manifest.mpd');
write_file($spaced_manifest, '<MPD><SegmentTemplate timescale="1" startNumber="1" '
	. 'initialization="https://fixture/init" media="https://fixture/segment$Number$">'
	. '<SegmentTimeline><S d="1" r="1"/></SegmentTimeline></SegmentTemplate></MPD>');
($status, $out, $error) = convert_manifest(URI::file->new($spaced_manifest)->as_string);
is($status, 0, 'converter opens an encoded file URL containing spaces');
is($out, 'fLaC' . $last_metadata . 'frame1frame2', 'encoded file URL produces the expected stream');

SKIP: {
	skip 'simulated Windows drive path requires a non-Windows filesystem', 2 if $^O eq 'MSWin32';
	my $drive_dir = File::Spec->catdir($dir, 'C:', 'cache with spaces');
	make_path($drive_dir);
	write_file(File::Spec->catfile($drive_dir, 'manifest.mpd'), '<MPD><SegmentTemplate timescale="1" '
		. 'initialization="https://fixture/init" media="https://fixture/segment$Number$">'
		. '<SegmentTimeline><S d="1" r="1"/></SegmentTimeline></SegmentTemplate></MPD>');
	local $ENV{PERL5LIB} = File::Spec->catdir($dir, 'lib');
	local $ENV{TIDAL_TEST_FIXTURES} = $dir;
	my $runner = 'use FindBin; $FindBin::Bin = shift; chdir shift or die $!; '
		. 'my $script = shift; local $^O = "MSWin32"; do $script; die $@ || $!;';
	my $err = gensym;
	my $pid = open3(undef, my $stdout, $err, $^X, '-e', $runner,
		File::Spec->catdir($FindBin::Bin, '..', 'Bin'), $dir,
		File::Spec->catfile($FindBin::Bin, '..', 'Bin', 'mpd-to-flac'),
		'file:///C:/cache%20with%20spaces/manifest.mpd');
	binmode $stdout;
	local $/;
	my $windows_out = <$stdout> // '';
	my $windows_err = <$err> // '';
	waitpid($pid, 0);
	is($? >> 8, 0, 'converter opens a Windows drive file URL') or diag $windows_err;
	is($windows_out, 'fLaC' . $last_metadata . 'frame1frame2', 'Windows drive URL produces the expected stream');
}

my $init_final = box('moov', box('dfLa', pack('N', 0) . $last_metadata));
write_file(File::Spec->catfile($dir, 'init'), $init_final);
($status, $out, $error) = convert();
is($status, 0, 'converter accepts an already-final STREAMINFO block');
is($out, 'fLaC' . $last_metadata . 'frame1frame2',
	'already-final STREAMINFO remains unchanged');
write_file(File::Spec->catfile($dir, 'init'), $init);

($status, $out, $error) = convert(1);
is($status, 0, 'boundary seek runs');
is($out, 'fLaC' . $last_metadata . 'frame2', 'boundary seek starts at the next segment');

write_file($manifest, '<MPD><SegmentTemplate timescale="1" startNumber="1" '
	. 'initialization="https://fixture/init" media="https://fixture/segment$Number$">'
	. '<SegmentTimeline><S d="60" r="1"/></SegmentTimeline></SegmentTemplate></MPD>');
($status, $out, $error) = convert(73);
is($status, 0, 'seek beyond one minute runs');
is($out, 'fLaC' . $last_metadata . 'frame2', 'seek begins at the containing segment');

write_file(File::Spec->catfile($dir, 'init'), box('moov', 'no FLAC'));
($status, $out, $error) = convert();
isnt($status, 0, 'missing STREAMINFO fails');
like($error, qr/did not contain FLAC STREAMINFO/, 'missing STREAMINFO is reported');
is($out, '', 'missing STREAMINFO produces no audio');

write_file(File::Spec->catfile($dir, 'init'), $init);
unlink File::Spec->catfile($dir, 'segment2') or die "unlink segment2: $!";
($status, $out, $error) = convert();
isnt($status, 0, 'segment download failure is an error');
like($error, qr/segment download failed \(404\)/, 'segment failure is reported');

SKIP: {
	my $flac = $ENV{TIDAL_TEST_FLAC};
	skip 'set TIDAL_TEST_FLAC to an available flac binary', 8 unless $flac && -x $flac;
	my $raw = pack('s<*', map { ($_ * 101) % 60000 - 30000 } 0 .. 7999);
	my $raw_path = File::Spec->catfile($dir, 'input.raw');
	my $flac_path = File::Spec->catfile($dir, 'input.flac');
	write_file($raw_path, $raw);
	my $encoded = system($flac, '--silent', '--force-raw-format', '--endian=little',
		'--sign=signed', '--channels=2', '--bps=16', '--sample-rate=44100',
		'--no-padding', '--no-seektable', '-o', $flac_path, $raw_path) == 0;
	ok($encoded, 'generate real 16-bit CD-quality FLAC');
	skip 'FLAC encoder failed', 7 unless $encoded;

	open my $fh, '<:raw', $flac_path or die "open $flac_path: $!";
	local $/;
	my $flac_data = <$fh>;
	close $fh;
	my $info = substr($flac_data, 4, 38);
	my $offset = 4;
	while (1) {
		my $header = substr($flac_data, $offset, 4);
		my $length = unpack('N', "\0" . substr($header, 1, 3));
		$offset += 4 + $length;
		last if ord(substr($header, 0, 1)) & 0x80;
	}
	write_file(File::Spec->catfile($dir, 'init'), box('moov', box('dfLa', pack('N', 0) . $info)));
	write_file(File::Spec->catfile($dir, 'segment1'), box('mdat', substr($flac_data, $offset)));
	write_file($manifest, '<MPD><SegmentTemplate timescale="1" startNumber="1" '
		. 'initialization="https://fixture/init" media="https://fixture/segment$Number$">'
		. '<SegmentTimeline><S d="1"/></SegmentTimeline></SegmentTemplate></MPD>');
	my ($real_status, $real_flac, $real_error) = convert();
	is($real_status, 0, 'converter reconstructs a real FLAC stream') or diag $real_error;
	my $converted_path = File::Spec->catfile($dir, 'converted.flac');
	write_file($converted_path, $real_flac);
	for my $endian (qw(little big)) {
		my $err = gensym;
		my $pid = open3(undef, my $out, $err, $flac, '-dcs', '--force-raw-format',
			"--endian=$endian", '--sign=signed', '--', $converted_path);
		binmode $out;
		my $decoded = <$out> // '';
		my $stderr = <$err> // '';
		waitpid($pid, 0);
		my $expected = $endian eq 'little' ? $raw : pack('s>*', unpack('s<*', $raw));
		is($decoded, $expected, "real decoder produces correct $endian-endian 16-bit PCM") or diag $stderr;
	}
	ok(length($real_flac) > 42, 'reconstructed FLAC contains audio frames');
	SKIP: {
		my $sox = $ENV{TIDAL_TEST_SOX};
		skip 'set TIDAL_TEST_SOX to an available sox binary', 3 unless $sox && -x $sox;
		my $legacy_path = File::Spec->catfile($dir, 'legacy.flac');
		is(system($sox, '-q', '-t', 'flac', $converted_path, '-t', 'flac', '-C', '0', $legacy_path),
			0, 'legacy DASH FLAC re-encodes with Sox');
		my $err = gensym;
		my $pid = open3(undef, my $decoded_fh, $err, $flac, '-dcs', '--force-raw-format',
			'--endian=little', '--sign=signed', '--', $legacy_path);
		binmode $decoded_fh;
		my $decoded = <$decoded_fh> // '';
		my $stderr = <$err> // '';
		waitpid($pid, 0);
		is($?, 0, 'legacy re-encoded FLAC decodes') or diag $stderr;
		is($decoded, $raw, 'legacy re-encoding preserves the original PCM samples');
	}
}

SKIP: {
	my ($flac, $sox) = @ENV{qw(TIDAL_TEST_FLAC TIDAL_TEST_SOX)};
	skip 'set TIDAL_TEST_FLAC and TIDAL_TEST_SOX to available binaries', 11
		unless $flac && -x $flac && $sox && -x $sox;
	my $raw_path = File::Spec->catfile($dir, 'hires.raw');
	my $input_path = File::Spec->catfile($dir, 'hires.flac');
	my $converted_path = File::Spec->catfile($dir, 'hires-converted.flac');
	my $downsampled_path = File::Spec->catfile($dir, 'hires-48k.flac');
	my $legacy_path = File::Spec->catfile($dir, 'hires-legacy.flac');
	my $raw = pack('C*', 0x11, 0x22, 0x03, 0x04, 0x05, 0x06) x 4096;
	write_file($raw_path, $raw);
	my $encoded = system($flac, '--silent', '--force-raw-format', '--endian=little',
		'--sign=signed', '--channels=2', '--bps=24', '--sample-rate=192000',
		'--no-padding', '--no-seektable', '-o', $input_path, $raw_path) == 0;
	ok($encoded, 'generate real 24-bit/192 kHz FLAC');
	skip 'FLAC encoder failed', 10 unless $encoded;

	open my $fh, '<:raw', $input_path or die "open $input_path: $!";
	local $/;
	my $data = <$fh>;
	close $fh;
	my $offset = 4;
	while (1) {
		my $header = substr($data, $offset, 4);
		$offset += 4 + unpack('N', "\0" . substr($header, 1, 3));
		last if ord(substr($header, 0, 1)) & 0x80;
	}
	write_file(File::Spec->catfile($dir, 'init'), box('moov', box('dfLa', pack('N', 0) . substr($data, 4, 38))));
	write_file(File::Spec->catfile($dir, 'segment1'), box('mdat', substr($data, $offset)));
	write_file($manifest, '<MPD><SegmentTemplate timescale="1" startNumber="1" '
		. 'initialization="https://fixture/init" media="https://fixture/segment$Number$">'
		. '<SegmentTimeline><S d="1"/></SegmentTimeline></SegmentTemplate></MPD>');
	my ($real_status, $real_flac, $real_error) = convert();
	is($real_status, 0, 'remux real 192 kHz DASH audio') or diag $real_error;
	my $info = unpack('N', substr($real_flac, 18, 4));
	is($info >> 12, 192000, 'remux retains the source sample rate');
	is((($info >> 4) & 31) + 1, 24, 'remux retains the source bit depth');
	write_file($converted_path, $real_flac);
	is(system($flac, '--silent', '-t', $converted_path), 0, 'remuxed Hi-Res FLAC decodes');
	my $sox_err = gensym;
	my $sox_pid = open3(my $sox_in, my $sox_out, $sox_err, $sox,
		'-q', '-t', 'flac', '-', '-t', 'flac', '-C', '0', '-');
	binmode $sox_in;
	binmode $sox_out;
	print {$sox_in} $real_flac or die "Cannot feed Sox: $!";
	close $sox_in;
	my $legacy_flac = <$sox_out> // '';
	my $sox_stderr = <$sox_err> // '';
	waitpid($sox_pid, 0);
	is($?, 0, 'legacy DASH re-encodes Hi-Res FLAC through pipes') or diag $sox_stderr;
	write_file($legacy_path, $legacy_flac);
	my $err = gensym;
	my $pid = open3(undef, my $decoded_fh, $err, $flac, '-dcs', '--force-raw-format',
		'--endian=little', '--sign=signed', '--', $legacy_path);
	binmode $decoded_fh;
	my $decoded = <$decoded_fh> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	is($decoded, $raw, 'legacy re-encoding preserves 24-bit PCM samples') or diag $stderr;
	my $resampled = system($sox, '-q', '-t', 'flac', $converted_path,
		'-t', 'flac', '-C', '0', '-r', '48000', $downsampled_path) == 0;
	ok($resampled, 'LMS-style Sox pipeline resamples the FLAC');
	skip 'Sox resampling failed', 3 unless $resampled;
	open $fh, '<:raw', $downsampled_path or die "open $downsampled_path: $!";
	my $output = <$fh>;
	close $fh;
	$info = unpack('N', substr($output, 18, 4));
	is($info >> 12, 48000, 'resampled FLAC is 48 kHz');
	is((($info >> 4) & 31) + 1, 24, 'resampled FLAC remains 24-bit');
	is(system($flac, '--silent', '-t', $downsampled_path), 0, 'resampled FLAC decodes');
}

done_testing();
