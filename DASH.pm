package Plugins::TIDAL::DASH;

use strict;
use warnings;

sub timeline {
	my ($xml) = @_;
	my ($timescale) = $xml =~ /timescale="(\d+)"/;
	$timescale ||= 1;
	my ($duration) = $xml =~ /\bduration="(\d+)"/;
	my @durations;

	while ($xml =~ /<S\b([^>]*?)\/>/g) {
		my $attrs = $1;
		my ($d) = $attrs =~ /\bd="(\d+)"/;
		next if !$d;
		my ($repeat) = $attrs =~ /\br="(-?\d+)"/;
		$repeat = 0 if !defined $repeat || $repeat < 0;
		push @durations, ($d) x ($repeat + 1);
	}

	if (!@durations && $duration) {
		my ($media_duration) = $xml =~ /mediaPresentationDuration="PT(?:(\d+(?:\.\d+)?)S)"/;
		if ($media_duration) {
			my $count = int(($media_duration * $timescale) / $duration + 0.999999);
			@durations = ($duration) x $count;
		}
	}

	return { timescale => $timescale, durations => \@durations };
}

sub segment_at {
	my ($timeline, $seconds) = @_;
	my $scale = $timeline->{timescale};
	my $target = $seconds * $scale + 0.0000001;
	my $elapsed = 0;
	my $durations = $timeline->{durations};
	for (my $i = 0; $i < @$durations; $i++) {
		return ($i, $elapsed / $scale) if $elapsed + $durations->[$i] > $target;
		$elapsed += $durations->[$i];
	}
	return (scalar @$durations, $elapsed / $scale);
}

1;
