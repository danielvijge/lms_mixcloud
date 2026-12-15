package Plugins::MixCloud::Plugin;

# Plugin to stream audio from Mixcloud
#
# Released under GNU General Public License version 2 (GPLv2)
#
# Written by Christian Mueller (first release), 
#   Daniel Vijge (improvements),
#   KwarkLabs (added functionality)
#
# See file LICENSE for full license details

use strict;

use base qw(Slim::Plugin::OPMLBased);
use utf8;

use URI::Escape;
use JSON::XS qw(decode_json);

use File::Spec::Functions qw(:ALL);
use List::Util qw(min max);
use Date::Parse;
use Data::Dump qw(dump);
use HTTP::Request;

use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Slim::Plugin::OPMLBased;

use Plugins::MixCloud::ProtocolHandler;
use Plugins::MixCloud::Oauth2;

my $cache;

use constant CLOUDCAST_OFFSET_TTL => 30 * 60;

my $prefs = preferences('plugin.mixcloud');
my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.mixcloud',
	'defaultLevel' => 'ERROR',
	'description'  => string('PLUGIN_MIXCLOUD'),
});

$prefs->init({ useBuffered => 1, helper_application => 'bundled', helper_application_custom_path => "", hide_exclusive => 1 });

sub _provider {
	$log->debug('_provider started');
	my ($client, $url, $args) = @_;
	return Plugins::MixCloud::ProtocolHandler::getMetadataFor($client, $url, $args);
}

sub _parseTracks {
	$log->debug('_partTracks started');
	my ($client, $json, $menu) = @_;
	my $args = { params => {isPlugin => 1}};
	my $data = $json->{'data'}; 
	for my $entry (@$data) {
		if ($prefs->get('hide_exclusive') eq 1 && $entry->{'is_exclusive'} eq 1) { next; }
		push @$menu, Plugins::MixCloud::ProtocolHandler::makeCacheItem($client, $entry, $args);
	}
	$log->debug('_partTracks ended');
}

sub tracksHandler {
	$log->debug('tracksHandler started');
	my ($client, $callback, $args, $passDict) = @_;

	my $index    = ($args->{'index'} || 0); # ie, offset
    
	my $quantity = $args->{'quantity'} || 200;
	my $total = $args->{'total'} || '';
	my $searchType = $passDict->{'type'};

	my $parser = $passDict->{'parser'} || \&_parseTracks;
	my $params = $passDict->{'params'} || '';

	$params =~ s/\/$//;     # Strip possible trailing / because one always added below

	$log->debug('search type: ' . $searchType);
	$log->debug("index: " . $index);
	$log->debug("quantity: " . $quantity);
	$log->debug("params: " . $params);

	my $menu = [];

	my $max = min($quantity - scalar @$menu, 200); # api allows max of 200 items per response
	$log->debug("max: " . $max);
	my $method = "https";
	my $uid = $passDict->{'uid'} || '';
	my $resource = "";
	if ($searchType =~ /^categories/) {
		# limit on categories API call is not honored.
		if ($params eq "") {
			$resource = "categories";
		}else{
			# This gets the contents of a category.
			# Only categories 1 to 40 will be returned regardless of offset and limit parameters.
			$resource = $params;
			$params = "";
		}			
	}
	
	if ($searchType eq 'search') {
		$resource = "search";
		$params = "&q=".$args->{'search'}."&type=cloudcast"; 
	}
	
	if ($searchType eq 'usersearch') {
		$resource = "search";
		$params = "&q=".$args->{'search'}."&type=user"; 
	}
	
	if ($searchType eq 'tags') {
		if ($params eq "") {
			$resource = "search";
			$params = "&q=".$args->{'search'}."&type=tag";
		}else{
			$resource = $params;
			$params = "";
		}			 
	}
	if ($searchType eq 'following' || $searchType eq 'favorites' || $searchType eq 'cloudcasts' || $searchType eq 'user') {
		$resource = $params;
		$params = '';
		if (substr($resource,0,2) eq 'me') {
			if (Plugins::MixCloud::Oauth2::isLoggedIn()) {
				$method = "https";
				$params = "";
			}				
		}		
	}
	
	if ($searchType eq 'cloudcasts' && $passDict->{'total'}) {
		my $url = "$method://api.mixcloud.com/$resource/";
		my $total = $passDict->{'total'};
		my $hide = $prefs->get('hide_exclusive');
		if ($index >= $total) {
			return $callback->({ items => [], offset => $index, total => $total });
		}

		# Hidden tracks shift API offsets. Count only the visible tracks
		# between the nearest known page boundary and the requested index.
		my $key = "cloudcast_offsets:$resource:$total";
		my ($offset, $skip) = ($index, 0);
		if ($hide && $index) {
			my $offsets = $cache->get($key) || {};
			my $start = max(0, grep { $_ <= $index } keys %$offsets);
			$offset = $offsets->{$start} || 0;
			$skip = $index - $start;
		}
		return _getCloudcasts($client, $callback, $url, $index, $quantity, $total,
			$hide, $key, $offset, $skip, $menu);
	}

	my $queryUrl;
	if ($quantity == 1) {
        $queryUrl = "$method://api.mixcloud.com/$resource/?offset=$index&limit=$quantity" . $params;
	} else {
		$queryUrl = "$method://api.mixcloud.com/$resource/?limit=$quantity" . $params;
	}
	
	_getTracks($client, $searchType, $index, $quantity, $queryUrl, 0, $parser, $callback, $menu, $total);
	$log->debug('tracksHandler ended');
}
		
sub _getCloudcasts {
	my ($client, $callback, $url, $index, $quantity, $total, $hide, $key, $offset, $skip, $menu) = @_;

	my $limit = min(100, $skip + $quantity - @$menu);
	_requestTracks("$url?offset=$offset&limit=$limit", $callback, sub {
		my $json = shift;
		my $data = $json->{'data'} || [];
		$offset += @$data;

		my @visible = grep { !$hide || !$_->{'is_exclusive'} } @$data;
		my $discard = min($skip, scalar @visible);
		splice(@visible, 0, $discard);
		$skip -= $discard;
		_parseTracks($client, { data => \@visible }, $menu);

		my $more = @$data && $json->{'paging'}->{'next'};
		my $end = $index - $skip + @$menu;
		if ($hide && $more) {
			my $offsets = $cache->get($key) || {};
			$offsets->{$end} = $offset;
			$cache->set($key, $offsets, CLOUDCAST_OFFSET_TTL);
		}
		if ($more && @$menu < $quantity) {
			return _getCloudcasts($client, $callback, $url, $index, $quantity, $total,
				$hide, $key, $offset, $skip, $menu);
		}

		# The profile count includes exclusives. Discount those seen so far.
		$callback->({
			items => $menu,
			offset => $index,
			total => $more ? $end + max(1, $total - $offset) : $end,
		});
	});
}

sub _getTracks {
	$log->debug('_getTracks started');
	my ($client, $searchType, $index, $quantity, $queryUrl, $cursor, $parser, $callback, $menu, $total) = @_;
	
	_requestTracks($queryUrl, $callback, sub {
		my $json = shift;
		my $nextPage = $json->{'paging'}->{'next'} || '';
		$log->debug('_getTracks next page: ' . $nextPage);

		$parser->($client, $json, $menu, $searchType);

		if ($total eq '') {
			# This limits search results to 400
			$total = 400;
		} elsif ($searchType =~ /^categories/) {
			$total = @$menu;
		} elsif (scalar @$menu <= $quantity ) {
			$total = $index + @$menu;
			$log->debug("short page, truncate total to $total");
		}

		$log->debug("this page: " . scalar @$menu . " total: $total" . " quantity: " . $quantity);

		# Unless fetching just one track then we need to recursively call _getTracks to calculate the total number.
		if ((($total >= $quantity || $total % $quantity != 0) && $nextPage eq '') || $quantity == 1 || scalar @$menu >= $total) {
			if ($searchType eq 'user') {
				$callback->($menu);
			}else{
				_callbackTracks($menu, $index, $quantity, $callback);
			}
		} else {
			$cursor = $total + 1;
			_getTracks($client, $searchType, $index, $quantity, $nextPage, $cursor, $parser, $callback, $menu, $total);
		}
	});
	$log->debug('_getTracks ended');
}

sub _requestTracks {
	my ($queryUrl, $callback, $success) = @_;

	my $request = HTTP::Request->new( 'GET' => $queryUrl );
	$request->protocol('HTTP/1.1');	# Force request because, since May 2026, seen destination rejecting HTTP/1.0 which is LMS default
	my $params = { request => $request };
	my %headers;

	if (Plugins::MixCloud::Oauth2::isLoggedIn()) {
		$headers{'Authorization'} = 'Bearer ' . Plugins::MixCloud::Oauth2::getAccessToken();
	}

	$headers{'Connection'} = 'close';	# BAD BAD force close to try to prevent keep-alive in http/1.1

	$log->info("Mixcloud API call to ".$queryUrl);

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $json = eval { decode_json($http->content) };
			$log->warn($@) if $@;
			$success->($json);
		},
		sub {
			$log->error("Error: $_[1]");
			if ($_[1] eq '401 Unauthorized') {
				Plugins::MixCloud::Oauth2::removeTokens();
			}
			$callback->([ { name => $_[1], type => 'text' } ]);
		},
		$params
		
	)->get($queryUrl, %headers);
}

sub _callbackTracks {
	$log->debug('_callbackTracks started');
	my ( $menu, $index, $quantity, $callback ) = @_;

	my $total = scalar @$menu;
	if ($quantity ne 1) {
        $quantity = min($quantity, $total - $index);
    }	
	
	my $returnMenu = [];
	
	if (scalar @$menu == 1) {
        $returnMenu = $menu;
    } else {	
		my $i = 0;
		my $count = 0;
		for my $entry (@$menu) {
			if ($i >= $index && $count < $quantity) {
				push @$returnMenu, $entry;
				$count++;
			}
			$i++;
		}
	}
	$callback->({
		items  => $returnMenu,
		offset => $index,
		total  => $total,
	});
    $log->debug('_callbackTracks ended');
}

sub urlHandler {
	$log->debug('urlHandler started');
	my ($client, $callback, $args) = @_;

	my $url = $args->{'search'};
	
	$url =~ s/ com/.com/;
	$url =~ s/www /www./;
	$url =~ s/http:\/\/ /https:\/\//;
	my ($id) = $url =~ m{^https://(?:www|m).mixcloud.com/(.*)$};
	my $queryUrl = "https://api.mixcloud.com/" . $id ;
	return unless $id;

	my $request = HTTP::Request->new( 'GET' => $queryUrl );
	$request->protocol('HTTP/1.1');	# Force request because, since May 2026, seen destination rejecting HTTP/1.0 which is LMS default
	my $params->{request} = $request;
	my %headers;
	$headers{'Connection'} = 'close';	# BAD BAD force close to try to prevent keep-alive in http/1.1

	$log->info("Mixcloud API call to ".$queryUrl);

	my $fetch = sub {
		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $http = shift;
				my $item = eval { decode_json($http->content) };
				$log->warn($@) if $@;
				my $args = { params => {isPlugin => 1}};
				$callback->( { items => [ Plugins::MixCloud::ProtocolHandler::makeCacheItem($client, $item, $args) ] } );
			},
			sub {
				$log->error("Error: $_[1]");
				$callback->([ { name => $_[1], type => 'text' } ]);
			},
			$params
		)->get($queryUrl, %headers);
	};
		
	$fetch->();
	$log->debug('urlHandler ended');
}

sub _parseCategories {
	$log->debug('_parseCategories started');
	my ($client, $json, $menu, $searchType) = @_;
	my $i = 0;
	my $data = $json->{'data'};
	# Ensure that categories are sorted by name.
	$data = [ sort { uc($a->{name}) cmp uc($b->{name}) } @$data ];
	for my $entry (@$data) {
		my $format = $entry->{'format'};
		if ($searchType =~ /$format$/) {
			my $name = $entry->{'name'};
			my $slug = $entry->{'slug'};
			my $url = $entry->{'url'};
			my $key = substr($entry->{'key'},1)."cloudcasts/";
	
			push @$menu, {
				name => $name,
				type => 'link',
				url => \&tracksHandler,
				passthrough => [ { type => 'categories', params => $key} ]
			};
        }        
	}
	$log->debug('_parseCategories ended');
}

sub _parseTags {
	$log->debug('_parseTags started');
	my ($client, $json, $menu) = @_;
	my $i = 0;
	my $data = $json->{'data'};	
	for my $entry (@$data) {
		my $name = $entry->{'name'};
		my $format = $entry->{'format'};
		my $slug = $entry->{'slug'};
		my $url = $entry->{'url'};
		my $key = substr($entry->{'key'},1);
		push @$menu, {
			name => $name,
			type => 'link',
			url => \&_tagHandler,
			passthrough => [ { params => $key} ]
		};
	}
	$log->debug('_parseTags ended');
}

sub _parseUsers {
	$log->debug('_parseUsers started');
	my ($client, $json, $menu) = @_;
	my $i = 0;
	my $data = $json->{'data'};
	for my $entry (@$data) {
		my $name = $entry->{'name'};
		my $username = $entry->{'username'};
		my $key = substr($entry->{'key'},1);
		my $icon = "";
		if (defined $entry->{'pictures'}->{'large'}) {
			$icon = $entry->{'pictures'}->{'large'};
		}else{
			if (defined $entry->{'pictures'}->{'medium'}) {
				$icon = $entry->{'pictures'}->{'medium'};
			}
		}
		push @$menu, {
			name => $name,
			type => 'link',
			url => \&tracksHandler,
			icon => $icon,
			image => $icon,
			cover => $icon,
			passthrough => [ { type=>'user', params => $key, parser=>\&_parseUser} ]
		};
	}
	$log->debug('_parseUsers ended');
}

sub _parseUser {
	$log->debug('_parseUser started');
	my ($client, $json, $menu) = @_;
	my $key = substr($json->{'key'},1);
	my $isCurrentUser = ($json->{'is_current_user'} ne '');

	if ($json->{'following_count'} > 0) {
		push(@$menu, 
			{ name => string('PLUGIN_MIXCLOUD_FOLLOWING'), type => 'link',
				url  => \&tracksHandler, passthrough => [ { total => $json->{'following_count'},type => 'following',params => $key."following",parser => \&_parseUsers } ] }
		);
	}

	if ($json->{'favorite_count'} > 0) {
		push(@$menu, 
			{ name => string('PLUGIN_MIXCLOUD_FAVORITES'), type => 'playlist',
				url  => \&tracksHandler, passthrough => [ { total => $json->{'favorite_count'},type => 'favorites',params => $key."favorites" } ] }
		);
	}

	if ($json->{'cloudcast_count'} > 0) {
		push(@$menu, 
			{ name => string('PLUGIN_MIXCLOUD_CLOUDCASTS'), type => 'playlist',
				url  => \&tracksHandler, passthrough => [ { total => $json->{'cloudcast_count'},type => 'cloudcasts',params => $key."cloudcasts"} ] }
		);
	}
	$log->debug('_parseUser ended');
}

sub _tagHandler {
	$log->debug('_tagHandler started');
	my ($client, $callback, $args, $passDict) = @_;
	my $params = $passDict->{'params'} || '';
	my $callbacks = [
		{ name => string('PLUGIN_MIXCLOUD_POPULAR'), type => 'link',   
			url  => \&tracksHandler, passthrough => [ {type=>'tags', params=>$params.'popular/'} ], },
		
		{ name => string('PLUGIN_MIXCLOUD_LATEST'), type => 'link',   
			url  => \&tracksHandler, passthrough => [ {type=>'tags', params=>$params.'latest/' } ], },

	];
	$callback->($callbacks);
	$log->debug('_tagHandler ended');
}

sub initPlugin {
	$log->debug('initPlugin started');
	my $class = shift;

	$cache = Slim::Utils::Cache->new('mixcloud', $class->_pluginDataFor('cacheVersion'));
	
	$class->SUPER::initPlugin(
		feed   => \&toplevel,
		tag    => 'mixcloud',
		menu   => 'radios',
		is_app => $class->can('nonSNApps') ? 1 : undef,
		weight => 10,
	);
	
	# clear the cache when there is a new access token
	$prefs->setChange(sub {
		my ($pref, $new, $obj, $old) = @_;
		$cache->clear;
	}, 'access_token');
	
	if (!$::noweb) {
		require Plugins::MixCloud::Settings;
		Plugins::MixCloud::Settings->new;
	}

	Slim::Formats::RemoteMetadata->registerProvider(
		match => qr/mixcloud/,
		func => \&_provider,
	);

	Slim::Player::ProtocolHandlers->registerHandler(
		mixcloud => 'Plugins::MixCloud::ProtocolHandler'
	);

	# remove old settings
	if ($prefs->get('apiKey')) {
		$prefs->remove('apiKey');
	}

	$log->debug('initPlugin ended');
}

sub shutdownPlugin {
	$log->debug('shutdownPlugin started');
	my $class = shift;
}

sub getDisplayName { 'PLUGIN_MIXCLOUD' }

sub playerMenu { shift->can('nonSNApps') ? undef : 'RADIO' }

sub toplevel {
	$log->debug('toplevel started');
	my ($client, $callback, $args) = @_;

	my $callbacks = [
		
		{ name => string('PLUGIN_MIXCLOUD_MUSIC') . ' ' . string('PLUGIN_MIXCLOUD_CATEGORIES'), type => 'link',   
			url  => \&tracksHandler, passthrough => [ {type=>'categories_music', parser => \&_parseCategories } ], },
				 
		{ name => string('PLUGIN_MIXCLOUD_TALK') . ' ' . string('PLUGIN_MIXCLOUD_CATEGORIES'), type => 'link',   
			url  => \&tracksHandler, passthrough => [ {type=>'categories_talk', parser => \&_parseCategories } ], },
		
		{ name => string('PLUGIN_MIXCLOUD_MYSEARCH'), type => 'link',   
			url  =>sub{
				my ($client, $callback, $args) = @_;
				my $searchcallbacks = [
						{ name => string('PLUGIN_MIXCLOUD_SEARCH'), type => 'search',   
							url  => \&tracksHandler, passthrough => [ { type => 'search' } ], },
				
						{ name => string('PLUGIN_MIXCLOUD_TAGS'), type => 'search',   
							url  => \&tracksHandler, passthrough => [ { type => 'tags',parser => \&_parseTags } ], },
						
						{ name => string('PLUGIN_MIXCLOUD_SEARCH_USER'), type => 'search',   
							url  => \&tracksHandler, passthrough => [ { type => 'usersearch',parser => \&_parseUsers } ], }
				];				
				$callback->($searchcallbacks);							
			}, passthrough => [ { type => 'search' } ], },

		{ name => string('PLUGIN_MIXCLOUD_URL'), type => 'search', url  => \&urlHandler }
	];
	
	if (Plugins::MixCloud::Oauth2::isLoggedIn()) {
		unshift(@$callbacks, 
			{ name => string('PLUGIN_MIXCLOUD_MYMIXCLOUD'), type => 'link',
			url  => \&tracksHandler, passthrough => [ { type=>'user', params => 'me/',parser=>\&_parseUser} ] }
		);
	}
	
	$log->debug('toplevel ended');
	$callback->($callbacks);
}

1;
