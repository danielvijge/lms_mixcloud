package Plugins::MixCloud::Oauth2;

# Plugin to stream audio from Mixcloud
#
# Released under GNU General Public License version 2 (GPLv2)
#
# Written by Daniel Vijge
#
# See file LICENSE for full license details

use strict;
use base qw(Slim::Web::Settings);

use MIME::Base64 qw(encode_base64);
use JSON::XS qw(decode_json);

use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Cache;

use Slim::Networking::Async::HTTP;

use constant CLIENT_ID => "2aB9WjPEAButp4HSxY";
use constant CLIENT_SECRET => "scDXfRbbTyDHHGgDhhSccHpNgYUa7QAW";

my $log   = logger('plugin.mixcloud');
my $prefs = preferences('plugin.mixcloud');
my $cache = Slim::Utils::Cache->new;

sub isLoggedIn {
	$log->debug('isLoggedIn started.');
	return ($prefs->get('access_token') ne '');
}

sub getAccessToken {
	$log->debug('getAccessToken started.');
	return $prefs->get('access_token');
}

sub getAuthorizationToken {
	$log->debug('getAuthorizationToken started');
	
	my $cb = shift;
	my ($class, $client, $params, $callback, @args) = @_;
	
	my $tokenurl = "https://www.mixcloud.com/oauth/access_token/";
	my $request = HTTP::Request->new( 'POST' => $tokenurl );
	$request->protocol('HTTP/1.1');	# Force request because, since May 2026, seen destination rejecting HTTP/1.0 which is LMS default
	
	$request->header('Connection' => 'close');	# BAD BAD force close to try to prevent keep-alive in http/1.1
	$request->header('Content-Type' => 'application/x-www-form-urlencoded');
	$request->header('Authorization' => 'Basic '.encode_base64(CLIENT_ID.":".CLIENT_SECRET, '')); # no newline, force with ''
	$request->content('grant_type=authorization_code&code='.$params->{code}.'&redirect_uri=https://danielvijge.github.io/lms_mixcloud/app.html');

	$log->info("Mixcloud OAuth call to ".$tokenurl);

	# Mixcloud's OAuth endpoint answers with "Content-Encoding: identity".
	# SimpleAsyncHTTP in LMS < 9.2 tries to inflate any Content-Encoding,
	# which mangles the JSON (fixed in LMS 9.2, see issue #46). The
	# lower-level Async::HTTP client never decodes the body, so it works
	# on every LMS version.
	Slim::Networking::Async::HTTP->new->send_request({
		request => $request,
		Timeout => 30,
		onBody  => sub {
			my $http = shift;
			my $content = $http->response->content;
			my $json = eval { decode_json($content) };
			$log->warn($@) if $@;
			my $token;
			if ($json->{"access_token"}) {
				$token = $json->{"access_token"};
				$log->debug("Access token: ".$token);
				$prefs->set('access_token', $token);
			}else{
				$log->error("Error: Failed to extract access token from response");
				$log->error("Response received: " . $content);
			}
			delete $params->{code};
			$cb->($class, $client, $params, $callback, @args) if $cb;
		},
		onError => sub {
			$log->error("Error: $_[1]");
			$params->{login_error} = $_[1];
			delete $params->{code};
			$cb->($class, $client, $params, $callback, @args) if $cb;
		},
	});
}

sub logout {
	$log->debug('logout started.');

	my $cb = shift;
	my @params = @_;

	$log->info('Logging out...');
	
	if (isLoggedIn()) {

		my $revokeurl = "https://www.mixcloud.com/oauth/revoke/";
		my $request = HTTP::Request->new( 'POST' => $revokeurl );
		$request->protocol('HTTP/1.1');	# Force request because, since May 2026, seen destination rejecting HTTP/1.0 which is LMS default
		
		$request->header('Connection' => 'close');	# BAD BAD force close to try to prevent keep-alive in http/1.1
		$request->header('Content-Type' => 'application/x-www-form-urlencoded');
		$request->header('Authorization' => 'Basic '.encode_base64(CLIENT_ID.":".CLIENT_SECRET, '')); # no newline, force with ''
		$request->content('token='.getAccessToken(). '&token_type_hint=access_token');

		$log->info("Mixcloud API call to ".$revokeurl);

		Slim::Networking::Async::HTTP->new->send_request({
			request => $request,
			Timeout => 30,
			onBody  => sub {
				my $http = shift;
				my $response = $http->response;
				if ($response->code eq 200) {
					$log->info("Access token revoked by logging out");
					removeTokens();
				}else{
					$log->error("Error: Failed to revoke access token");
				}
				delete @params[2]->{logout};
				$cb->(@params) if $cb;
			},
			onError => sub {
				$log->error("Error: $_[1]");
				$cb->({}) if $cb;
			},
		});

	}
	else {
		$log->warn('Request for logout, but you are not logged in');
	}
}

sub removeTokens {
	$log->debug('removeTokens started.');
	$prefs->remove('access_token');
	$cache->clear(); # clear cache, so any personal items are no longer available
	$log->info('Removed access token. You are now logged out of Mixcloud');
}

1;
