package Plugins::MixCloud::Settings;

# Plugin to stream audio from SoundCloud streams
#
# Released under GNU General Public License version 2 (GPLv2)
# Written Christian Mueller
# See file LICENSE for full license details

use strict;
use base qw(Slim::Web::Settings);

use JSON::XS qw(decode_json);

use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Slim::Utils::Cache;

my $log   = logger('plugin.mixcloud');
my $prefs = preferences('plugin.mixcloud');
my $cache = Slim::Utils::Cache->new('mixcloud');

sub name {
	return 'PLUGIN_MIXCLOUD';
}

sub page {
	return 'plugins/MixCloud/settings/basic.html';
}

sub prefs {
	my $class = shift;
	my @prefs = ( preferences('plugin.mixcloud'), qw(helper_application), qw(helper_application_custom_path), qw(hide_exclusive) );
	push @prefs, qw(useBuffered) unless Slim::Player::Protocols::HTTP->can('canEnhanceHTTP');
	return @prefs;
}

sub handler {
	$log->debug('handler started');
	my ($class, $client, $params, $callback, @args) = @_;
	$params->{"pref_useBuffered"} = 0 unless defined $params->{"pref_useBuffered"};

	if ($params->{code}) {
		Plugins::MixCloud::Oauth2::getAuthorizationToken(\&handler, @_);
		return;
	}
	elsif ($params->{logout}) {
		$log->debug('Request to log out');
		Plugins::MixCloud::Oauth2::logout(\&handler, @_);
		return;
	}

	if (Plugins::MixCloud::Oauth2::isLoggedIn()) {
		my $apiurl = "https://api.mixcloud.com/me/";
		my $request = HTTP::Request->new( 'GET' => $apiurl );
		$request->protocol('HTTP/1.1');	# Force request because, since May 2026, seen destination rejecting HTTP/1.0 which is LMS default
		
		$request->header('Connection' => 'close');	# BAD BAD force close to try to prevent keep-alive in http/1.1
		$request->header('Authorization' => 'Bearer '.Plugins::MixCloud::Oauth2::getAccessToken());

		$log->info("Mixcloud API call to ".$apiurl);

		Slim::Networking::Async::HTTP->new->send_request({
			request => $request,
			Timeout => 30,
			onBody  => sub {
				my $http = shift;
				my $content = $http->response->content;
				my $json = eval { decode_json($content) };
				$log->warn($@) if $@;
				if ($json->{"username"}) {
					$log->error('Logged in as '.$json->{username});
					$params->{username} = $json->{"username"};
				}else{
					$log->error("Error: Failed to extract user name from response");
					$log->error("Response received: " . $content);
				}
				$callback->($client, $params, $class->SUPER::handler($client, $params), @args) if $callback;
			},
			onError => sub {
				$log->error("Error: $_[1]");
				if ($_[1] eq '401 Unauthorized') {
					Plugins::MixCloud::Oauth2::removeTokens();
				}
				$callback->($client, $params, $class->SUPER::handler($client, $params), @args) if $callback;
			},
		});
	}
	else {
		$callback->($client, $params, $class->SUPER::handler($client, $params), @args);
	}
}

1;
