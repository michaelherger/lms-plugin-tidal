package Plugins::TIDAL::API::Auth;

use strict;
use Data::URIEncode qw(complex_to_query);
use JSON::XS qw(decode_json);
use MIME::Base64 qw(encode_base64 decode_base64);

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);

use Plugins::TIDAL::API qw(AURL SCOPES GRANT_TYPE_DEVICE);

use constant TOKEN_PATH => '/v1/oauth2/token';

# TIDAL decides per client which quality it serves, and the login client is
# capped at CD. Hi-Res playback requests use a client that is served Hi-Res,
# with a token exchanged from the login's refresh token. If that fails, CD
# quality is used.
use constant PLAYBACK_KS => 'WyI2QkRTU$.$mRwS$zlocUVCVGdVIiwieG$.$V1UG1ZN25ic$Fo5SUl$.$iTEFjUTkzc2hrYTFWTmhlVUFxTjZJY3N6alRHOD0iXQ';

my $cache = Slim::Utils::Cache->new();
my $log = logger('plugin.tidal');
my $prefs = preferences('plugin.tidal');

my (%deviceCodes, $cid, $sec, $playbackCid, $playbackSec);

sub init {
	my $class = shift;
	$cid = $prefs->get('cid');
	$sec = $prefs->get('sec');

	$class->_fetchKs(<DATA>) unless $cid && $sec;
}

sub initDeviceFlow {
	my ($class, $cb) = @_;

	$class->_call('/v1/oauth2/device_authorization', $cb, {
		scope => SCOPES
	});
}

sub pollDeviceAuth {
	my ($class, $args, $cb) = @_;

	my $deviceCode = $args->{deviceCode} || return $cb->();

	$deviceCodes{$deviceCode} ||= $args;
	$args->{expiry} ||= time() + $args->{expiresIn};
	$args->{cb}     ||= $cb if $cb;

	_delayedPollDeviceAuth($deviceCode, $args);
}

sub _delayedPollDeviceAuth {
	my ($deviceCode, $args) = @_;

	Slim::Utils::Timers::killTimers($deviceCode, \&_delayedPollDeviceAuth);

	if ($deviceCodes{$deviceCode} && time() <= $args->{expiry}) {
		__PACKAGE__->_call(TOKEN_PATH, sub {
			my $result = shift;

			if ($result) {
				if ($result->{error}) {
					Slim::Utils::Timers::setTimer($deviceCode, time() + ($args->{interval} || 2), \&_delayedPollDeviceAuth, $args);
					return;
				}
				else {
					_storeTokens($result)
				}

				delete $deviceCodes{$deviceCode};
			}

			$args->{cb}->($result) if $args->{cb};
		},{
			scope => SCOPES,
			grant_type => GRANT_TYPE_DEVICE,
			device_code => $deviceCode,
		});

		return;
	}

	# we have timed out
	main::INFOLOG && $log->is_info && $log->info("we have timed out polling for an access token");
	delete $deviceCodes{$deviceCode};

	return $args->{cb}->() if $args->{cb};

	$log->error('no callback defined?!?');
}

sub cancelDeviceAuth {
	my ($class, $deviceCode) = @_;

	return unless $deviceCode;

	Slim::Utils::Timers::killTimers($deviceCode, \&_delayedPollDeviceAuth);
	delete $deviceCodes{$deviceCode};
}

sub _fetchKs {
	my ($class, $data) = @_;

	($cid, $sec) = @{decode_json(decode_base64(($data =~ s/[\x24\x2e]//gr) . '=' x 2))};
	$prefs->set('cid', $cid);
	$prefs->set('sec', $sec);
}

sub refreshToken {
	my ( $class, $cb, $userId ) = @_;

	my $accounts = $prefs->get('accounts') || {};
	my $profile  = $accounts->{$userId};

	if ( $profile && (my $refreshToken = $profile->{refreshToken}) ) {
		$class->_call(TOKEN_PATH, sub {
			$cb->(_storeTokens(@_));
		},{
			grant_type => 'refresh_token',
			refresh_token => $refreshToken,
		});
	}
	else {
		$log->error('Did find neither access nor refresh token. Please re-authenticate.');
		# TODO expose warning on client
		$cb->();
	}
}

sub _storeTokens {
	my ($result) = @_;

	if ($result->{user} && $result->{user_id} && $result->{access_token}) {
		my $accounts = $prefs->get('accounts');

		my $userId = $result->{user_id};

		# have token expire a little early
		$cache->set("tidal_at_$userId", $result->{access_token}, $result->{expires_in} - 300);

		$result->{user}->{refreshToken} = $result->{refresh_token} if $result->{refresh_token};
		my %account = (%{$accounts->{$userId} || {}}, %{$result->{user}});
		$accounts->{$userId} = \%account;

		$prefs->set('accounts', $accounts);
	}

	return $result->{access_token};
}

# Exchange the stored refresh token for a token that is allowed to fetch Hi-Res.
# The secret goes in the form body: Basic auth is rejected for this client.
my %pendingPlayback;

sub refreshPlaybackToken {
	my ( $class, $cb, $userId ) = @_;

	# one exchange per account at a time: later callers get its result
	if ($pendingPlayback{$userId}) {
		push @{$pendingPlayback{$userId}}, $cb;
		return;
	}

	$pendingPlayback{$userId} = [ $cb ];

	_exchangePlaybackToken($userId, 0, sub {
		my $token = shift;
		$_->($token) foreach @{ delete $pendingPlayback{$userId} || [] };
	});
}

sub _exchangePlaybackToken {
	my ( $userId, $useLogin, $cb ) = @_;

	($playbackCid, $playbackSec) = @{decode_json(decode_base64((PLAYBACK_KS =~ s/[\x24\x2e]//gr) . '=' x 2))} unless $playbackCid;

	my $profile = ($prefs->get('accounts') || {})->{$userId} || {};

	# a refresh token issued to the Hi-Res client is kept apart from the login's
	my $playbackRefreshToken = !$useLogin && $profile->{playbackRefreshToken};
	my $refreshToken = $playbackRefreshToken || $profile->{refreshToken};

	unless ($refreshToken) {
		$log->error('Found neither access nor refresh token. Please re-authenticate.');
		return $cb->();
	}

	my $failed = sub {
		my $error = shift;

		# the Hi-Res client's refresh token may be stale, e.g. after a new login: try the login's once
		if ($playbackRefreshToken) {
			_updateAccount($userId, sub { delete $_[0]->{playbackRefreshToken} });
			return _exchangePlaybackToken($userId, 1, $cb);
		}

		$log->error("Hi-Res token refresh failed: $error");

		# don't try again on every track
		$cache->set("tidal_playback_failed_$userId", 1, 300);
		$cb->();
	};

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $response = shift;
			my $result = eval { decode_json($response->content) };

			return $failed->($@ || 'no access token') if $@ || !$result->{access_token};

			my $ttl = ($result->{expires_in} || 3600) - 300;
			$ttl = 60 if $ttl < 60;
			$cache->set("tidal_playback_at_$userId", $result->{access_token}, $ttl);

			if ($result->{refresh_token} && $result->{refresh_token} ne $refreshToken) {
				_updateAccount($userId, sub { $_[0]->{playbackRefreshToken} = $result->{refresh_token} });
			}

			$cb->($result->{access_token});
		},
		sub {
			my ($http, $error) = @_;
			$failed->($error);
		},
		{
			timeout => 15,
			cache => 0,
			expiry => 0,
		}
	)->post(AURL . TOKEN_PATH,
		'Content-Type' => 'application/x-www-form-urlencoded',
		complex_to_query({
			client_id     => $playbackCid,
			client_secret => $playbackSec,
			grant_type    => 'refresh_token',
			refresh_token => $refreshToken,
			scope         => SCOPES,
		}),
	);
}

# change the stored account, if it still exists
sub _updateAccount {
	my ( $userId, $change ) = @_;

	my $accounts = $prefs->get('accounts') || {};
	my $profile = $accounts->{$userId} || return;

	$change->($profile);
	$prefs->set('accounts', $accounts);
}

sub _call {
	my ( $class, $url, $cb, $params ) = @_;

	my $bearer = encode_base64(sprintf('%s:%s', $cid, $sec));
	$bearer =~ s/\s//g;

	$params->{client_id} ||= $cid;

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $response = shift;

			main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($response));
			my $result = eval { decode_json($response->content) };

			$@ && $log->error($@);
			main::INFOLOG && $log->is_info && $log->info(Data::Dump::dump($result));

			$cb->($result);
		},
		sub {
			my ($http, $error) = @_;

			$log->error("Error: $error");
			main::INFOLOG && $log->is_info && !$log->is_debug && $log->info(Data::Dump::dump($http->contentRef));
			main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($http));

			$cb->({
				error => $error || 'failed auth request'
			});
		},
		{
			timeout => 15,
			cache => 0,
			expiry => 0,
		}
	)->post(AURL . $url,
		'Content-Type' => 'application/x-www-form-urlencoded',
		'Authorization' => 'Basic ' . $bearer,
		complex_to_query($params),
	);
}

1;

__DATA__
$WyI0TjNu$.$NlExeDk1TEw1SzdwIiwib0tPWGZKVzM3$.$MWNYNnhhWjBQeWhnR05CZE5MbEJaZDRB$.$S0tZb3VnTWppaz0iXQ$
