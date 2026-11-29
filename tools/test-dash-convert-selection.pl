#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use Test::More;

my $harness = $ENV{LMS_TEST_HARNESS};
plan skip_all => 'set LMS_TEST_HARNESS to an LMS transcoder test harness' unless $harness && -f $harness;
require $harness;
require Slim::Player::TranscodingHelper;

{
	no warnings 'once';
	@T::PLUGIN_DIRS = ("$FindBin::Bin/..");
}
Slim::Player::TranscodingHelper::loadConversionTables();

sub select_for {
	my ($formats, $rate, $max, $members, $type) = @_;
	$type ||= 'mpd';
	my $client = T::Client->new(id => 'test', formats => $formats, max => $max);
	if ($members) {
		my @group = ($client, map {
			T::Client->new(id => 'member', formats => $_->{formats}, max => $_->{max})
		} @$members);
		$_->{group} = \@group for @group;
	}
	my $track = T::Track->new(type => $type, samplerate => $rate, samplesize => $rate > 44100 ? 24 : 16);
	my $song = Slim::Player::Song->new(track => $track, master => $client);
	return Slim::Player::TranscodingHelper::getConvertCommand2($song, $type, ['F'], ['T'], []);
}

for my $case (
	[ ['flc'], 'flc', 'native FLAC' ],
	[ ['pcm'], 'pcm', 'little-endian PCM' ],
	[ ['aif'], 'aif', 'big-endian PCM' ],
	[ ['mp3'], 'mp3', 'MP3-only player' ],
) {
	my $selected = select_for($case->[0], 44100, 48000);
	is($selected->{streamformat}, $case->[1], "$case->[2] selects a complete DASH pipeline");
	like($selected->{command}, qr/\[perl\].*\$START\$/, "$case->[2] passes the seek offset");
}
my $group = select_for(['flc', 'pcm', 'mp3'], 44100, 192000,
	[ { formats => ['pcm', 'mp3'], max => 48000 } ]);
is($group->{streamformat}, 'pcm', 'sync group uses a format supported by every member');

my $native = select_for(['flc'], 48000, 48000);
unlike($native->{command}, qr/\[sox\]/, '48 kHz FLAC passes through without resampling');
is($native->{sampleSize}, 24, '48 kHz pass-through retains 24-bit source metadata');
my $hires = select_for(['flc'], 192000, 192000);
unlike($hires->{command}, qr/\[sox\]/, '192 kHz FLAC passes through on a capable player');
my $downsampled = select_for(['flc'], 192000, 48000);
is($downsampled->{samplerateLimit}, 48000, 'LMS selects the 48 kHz player limit');
is($downsampled->{sampleSize}, 24, 'downsampling retains 24-bit source metadata');
like($downsampled->{command}, qr/\[sox\].*\$RESAMPLE\$/, 'LMS selects the standard Sox resampling pipeline');
my $tokenized = Slim::Player::TranscodingHelper::tokenizeConvertCommand2(
	$downsampled, '/tmp/manifest.mpd', 'file:///tmp/manifest.mpd', 0, 0
);
like($tokenized, qr/-r 48000\b/, 'LMS substitutes the 48 kHz resampling rate');
my $family = select_for(['flc'], 176400, 48000);
is($family->{samplerateLimit}, 44100, 'LMS preserves the 44.1 kHz sample-rate family');
my $limited_group = select_for(['flc'], 192000, 192000,
	[ { formats => ['flc'], max => 48000 } ]);
is($limited_group->{samplerateLimit}, 48000, 'LMS uses the lowest sync-group rate');

my $limited = select_for(['pcm'], 96000, 48000);
ok(!$limited, 'PCM is not selected when LMS requires downsampling');
my $mp3 = select_for(['mp3'], 96000, 48000);
is($mp3->{streamformat}, 'mp3', 'MP3 pipeline advertises its resampling capability');

my $legacy = select_for(['flc'], 44100, 44100, undef, 'mpt');
like($legacy->{command}, qr/\[sox\].*-C 0/, 'legacy DASH re-encodes native-rate FLAC');
my $legacy_downsampled = select_for(['flc'], 192000, 48000, undef, 'mpt');
like($legacy_downsampled->{command}, qr/\[sox\].*-C 0.*\$RESAMPLE\$/,
	'legacy DASH re-encodes FLAC while downsampling');
for my $format (qw(pcm aif mp3)) {
	my $converted = select_for([$format], 44100, 48000, undef, 'mpt');
	is($converted->{streamformat}, $format, "legacy DASH retains $format output");
}
{
	no warnings 'once';
	local $Slim::Utils::Prefs::MAXRATE = 320;
	my $limited_legacy = select_for(['flc', 'mp3'], 44100, 48000, undef, 'mpt');
	is($limited_legacy->{streamformat}, 'mp3', 'bitrate-limited legacy DASH selects MP3');
}

{
	no warnings 'redefine';
	local *Slim::Utils::Misc::findbin = sub { $_[0] eq 'flac' ? undef : "/fake/bin/$_[0]" };
	delete $Slim::Player::TranscodingHelper::binaries{flac};
	ok(!select_for(['pcm'], 44100, 48000), 'missing FLAC decoder prevents PCM selection');
}
{
	no warnings 'redefine';
	local *Slim::Utils::Misc::findbin = sub { $_[0] eq 'lame' ? undef : "/fake/bin/$_[0]" };
	delete $Slim::Player::TranscodingHelper::binaries{lame};
	ok(!select_for(['mp3'], 44100, 48000), 'missing MP3 encoder prevents MP3 selection');
}
{
	no warnings 'redefine';
	local *Slim::Utils::Misc::findbin = sub { $_[0] eq 'sox' ? undef : "/fake/bin/$_[0]" };
	delete $Slim::Player::TranscodingHelper::binaries{sox};
	ok(!select_for(['flc'], 192000, 48000), 'missing Sox prevents unsupported downsampling');
	ok(select_for(['flc'], 48000, 48000), 'missing Sox does not prevent native-rate playback');
	ok(!select_for(['flc'], 44100, 44100, undef, 'mpt'),
		'missing Sox does not silently bypass legacy FLAC re-encoding');
}

done_testing();
