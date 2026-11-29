#!/usr/bin/perl
use strict;
use warnings;
use File::Spec;
use FindBin;
use Test::More;

BEGIN {
	sub main::INFOLOG () { 0 }
	sub main::DEBUGLOG () { 0 }
	$INC{$_} = __FILE__ for qw(
		Slim/Utils/Accessor.pm Async/Util.pm Data/URIEncode.pm Date/Parse.pm
		JSON/XS.pm Slim/Networking/SimpleAsyncHTTP.pm Slim/Utils/Cache.pm
		Slim/Utils/Log.pm Slim/Utils/Prefs.pm Slim/Utils/Strings.pm
		Plugins/TIDAL/API.pm
	);
}

{
	package Slim::Utils::Accessor;
	sub mk_accessor {
		no strict 'refs';
		*{$_[0] . '::userId'} = sub { $_[0]{userId} };
	}
	package Async::Util;
	package Data::URIEncode;
	sub import {}
	package Date::Parse;
	sub import {}
	package JSON::XS;
	sub import {}
	package Slim::Networking::SimpleAsyncHTTP;
	package Slim::Utils::Cache;
	our (%values, %ttls);
	sub new { bless {}, shift }
	sub get { $values{$_[1]} }
	sub set { $values{$_[1]} = $_[2]; $ttls{$_[1]} = $_[3] }
	package Slim::Utils::Log;
	sub import {
		no strict 'refs';
		*{caller() . '::logger'} = sub { bless {}, 'TestLog' };
	}
	package TestLog;
	sub warn { push @main::warnings, $_[1] }
	package Slim::Utils::Prefs;
	sub import {
		no strict 'refs';
		*{caller() . '::preferences'} = sub { bless {}, 'TestPrefs' };
	}
	package Slim::Utils::Strings;
	sub import {}
	package Plugins::TIDAL::API;
	sub import {
		no strict 'refs';
		my $caller = caller();
		*{"${caller}::$_"} = sub () { 1 } for @_[1 .. $#_];
	}
	package Plugins::TIDAL::API::Auth;
	sub refreshPlaybackToken { $main::refreshes++; $_[1]->() }
	sub refreshToken { $_[1]->('standard') }
}

our ($refreshes, @warnings);
my $root = File::Spec->catdir($FindBin::Bin, '..');
require File::Spec->catfile($root, 'API', 'Async.pm');
my $api = bless { userId => 'test' }, 'Plugins::TIDAL::API::Async';

{
	no warnings 'redefine';
	local *Plugins::TIDAL::API::Async::_get = sub { $_[2]->($_[3]) };
	for my $quality (qw(LOW HIGH LOSSLESS HI_RES HI_RES_LOSSLESS)) {
		my $params;
		$api->getTrackUrl(sub { $params = shift }, 1, { audioquality => $quality });
		is($params->{_playback} || 0, $quality =~ /^HI_RES/ ? 1 : 0,
			"$quality uses the appropriate token profile");
	}
}

$Slim::Utils::Cache::values{tidal_at_test} = 'standard';
my @tokens;
$api->getToken(sub { push @tokens, shift }, 1);
$api->getToken(sub { push @tokens, shift }, 1);
is_deeply(\@tokens, ['standard', 'standard'], 'failed Hi-Res token uses the standard token');
is($refreshes, 1, 'subsequent requests do not immediately retry a failed refresh');
is($Slim::Utils::Cache::ttls{tidal_playback_retry_test}, 60, 'failed refresh has a bounded retry delay');
is(scalar @warnings, 1, 'the refresh failure is logged');
delete $Slim::Utils::Cache::values{tidal_playback_retry_test};
$api->getToken(sub {}, 1);
is($refreshes, 2, 'refresh is retried after the cooldown');
$Slim::Utils::Cache::values{tidal_playback_at_test} = 'hires';
$api->getToken(sub { push @tokens, shift }, 1);
is($tokens[-1], 'hires', 'a valid playback token takes precedence over the cooldown');

done_testing();
