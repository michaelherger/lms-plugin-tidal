#!/usr/bin/perl
use strict;
use warnings;

sub _box {
	my ($type, $payload) = @_;
	my $size = 8 + length($payload);
	return pack('N', $size) . $type . $payload;
}

sub _find_streaminfo_block {
	my ($init_data) = @_;
	my $streaminfo;

	my $search_from = 0;
	while (!$streaminfo) {
		my $type_pos = index($init_data, 'dfLa', $search_from);
		last if $type_pos < 4;

		my $size = unpack('N', substr($init_data, $type_pos - 4, 4));
		my $header = 8;
		my $box_off = $type_pos - 4;

		if ($size == 1) {
			last if $type_pos + 12 > length($init_data);
			my $high = unpack('N', substr($init_data, $type_pos + 4, 4));
			my $low  = unpack('N', substr($init_data, $type_pos + 8, 4));
			$size = ($high * 4294967296) + $low;
			$header = 16;
		}
		elsif ($size == 0) {
			$size = length($init_data) - $box_off;
		}

		if ($size >= $header && $box_off + $size <= length($init_data)) {
			my $payload = substr($init_data, $box_off + $header, $size - $header);
			if (length($payload) >= 4) {
				my $pos = 4;
				while ($pos + 4 <= length($payload)) {
					my $first = ord(substr($payload, $pos, 1));
					my $meta_type = $first & 0x7f;
					my $meta_len = unpack('N', "\0" . substr($payload, $pos + 1, 3));
					my $block_len = 4 + $meta_len;
					last if $pos + $block_len > length($payload);

					if ($meta_type == 0 && $meta_len == 34) {
						$streaminfo = substr($payload, $pos, $block_len);
						last;
					}

					$pos += $block_len;
				}
			}
		}

		$search_from = $type_pos + 4;
	}

	return $streaminfo;
}

sub _segment_start_index {
	my ($start_sec, $durations_ref, $scale) = @_;
	return 0 if !$start_sec;

	my $target = $start_sec * $scale;
	my $acc = 0;
	for (my $i = 0; $i < @$durations_ref; $i++) {
		$acc += $durations_ref->[$i];
		return $i if $acc > $target;
	}

	return scalar @$durations_ref;
}

sub _assert {
	my ($ok, $message) = @_;
	if (!$ok) {
		die "not ok - $message\n";
	}
	print "ok - $message\n";
}

my $streaminfo_payload = 'S' x 34;
my $streaminfo_block = pack('C', 0) . substr(pack('N', 34), 1) . $streaminfo_payload;

my $padding = pack('C', 4) . substr(pack('N', 2), 1) . 'xx';
my $dfla_payload = pack('N', 0) . $padding . $streaminfo_block;

my $init = _box('ftyp', 'isom')
	. _box('moov',
		_box('trak',
			_box('mdia',
				_box('minf',
					_box('stbl',
						_box('stsd', pack('N', 0) . pack('N', 1) . _box('fLaC', _box('dfLa', $dfla_payload)))
					)
				)
			)
		)
	);

my $found = _find_streaminfo_block($init);
_assert(defined $found, 'finds STREAMINFO in nested init data');
_assert(length($found) == 38, 'returns one FLAC metadata block header+payload');
_assert(($found eq $streaminfo_block), 'returns expected STREAMINFO block');

my @dur = (100, 100, 100, 100);
_assert(_segment_start_index(0, \@dur, 100) == 0, 'seek 0 starts at first segment');
_assert(_segment_start_index(1, \@dur, 100) == 1, 'exact boundary seeks to next segment');
_assert(_segment_start_index(1.5, \@dur, 100) == 1, 'mid-segment seek keeps current segment');
_assert(_segment_start_index(4, \@dur, 100) == 4, 'seek beyond duration returns end index');

print "all offline mpd-to-flac checks passed\n";
