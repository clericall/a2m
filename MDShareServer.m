#import "MDShareServer.h"
#import "MDLog.h"

#import <arpa/inet.h>
#import <errno.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

static NSString *const MDSharePortEnvironmentKey = @"MusicDropSharePort";

@interface MDShareServer ()
@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *routes;
@property (nonatomic, strong) NSArray<NSString *> *titles;
@end

static NSString *MDShareMimeType(NSString *path) {
	NSString *extension = path.pathExtension.lowercaseString;
	if ([extension isEqualToString:@"mp3"]) return @"audio/mpeg";
	if ([extension isEqualToString:@"m4a"] || [extension isEqualToString:@"m4b"] ||
		[extension isEqualToString:@"m4r"] || [extension isEqualToString:@"aac"]) return @"audio/mp4";
	if ([extension isEqualToString:@"wav"]) return @"audio/wav";
	if ([extension isEqualToString:@"aif"] || [extension isEqualToString:@"aiff"]) return @"audio/aiff";
	if ([extension isEqualToString:@"caf"]) return @"audio/x-caf";
	if ([extension isEqualToString:@"flac"]) return @"audio/flac";
	return @"application/octet-stream";
}

static NSString *MDShareLANAddress(void) {
	struct ifaddrs *interfaces = NULL;
	if (getifaddrs(&interfaces) != 0) {
		return nil;
	}
	NSString *result = nil;
	for (struct ifaddrs *cursor = interfaces; cursor; cursor = cursor->ifa_next) {
		if (!cursor->ifa_addr || !(cursor->ifa_flags & IFF_UP)) {
			continue;
		}
		if (cursor->ifa_addr->sa_family != AF_INET) {
			continue;
		}
		if (strcmp(cursor->ifa_name, "lo0") == 0) {
			continue;
		}
		struct sockaddr_in *address = (struct sockaddr_in *)cursor->ifa_addr;
		char buffer[INET_ADDRSTRLEN] = {0};
		inet_ntop(AF_INET, &address->sin_addr, buffer, sizeof(buffer));
		if (strlen(buffer) > 0) {
			result = [NSString stringWithUTF8String:buffer];
			break;
		}
	}
	freeifaddrs(interfaces);
	return result;
}

static BOOL MDShareSendAll(int fd, const void *bytes, size_t length) {
	const char *cursor = (const char *)bytes;
	while (length > 0) {
		ssize_t sent = send(fd, cursor, length, 0);
		if (sent <= 0) {
			if (sent < 0 && errno == EINTR) {
				continue;
			}
			return NO;
		}
		cursor += sent;
		length -= (size_t)sent;
	}
	return YES;
}

static void MDShareSend(int fd, NSString *status, NSString *contentType, NSData *body, BOOL head) {
	NSString *header = [NSString stringWithFormat:
		@"HTTP/1.1 %@\r\n"
		@"Content-Type: %@\r\n"
		@"Content-Length: %lu\r\n"
		@"Access-Control-Allow-Origin: *\r\n"
		@"Cache-Control: no-store\r\n"
		@"Connection: close\r\n"
		@"\r\n",
		status, contentType, (unsigned long)body.length];
	MDShareSendAll(fd, header.UTF8String, header.length);
	if (!head) {
		MDShareSendAll(fd, body.bytes, body.length);
	}
}

@implementation MDShareServer

+ (instancetype)sharedServer {
	static MDShareServer *server;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		server = [[MDShareServer alloc] init];
	});
	return server;
}

- (instancetype)init {
	self = [super init];
	if (self) {
		_listenFD = -1;
	}
	return self;
}

- (BOOL)isSharing {
	return _listenFD >= 0;
}

- (NSUInteger)trackCount {
	return self.routes.count;
}

- (nullable NSURL *)startSharingWithError:(NSError **)error {
	[self stopSharing];

	NSFileManager *manager = [NSFileManager defaultManager];
	NSMutableArray<NSString *> *files = [NSMutableArray array];
	for (NSString *directory in @[
		@"/var/mobile/Media/MusicDrop/downloads",
		@"/var/mobile/Media/MusicDrop/inbox",
	]) {
		for (NSString *name in [manager contentsOfDirectoryAtPath:directory error:nil]) {
			NSString *path = [directory stringByAppendingPathComponent:name];
			NSDictionary *attributes = [manager attributesOfItemAtPath:path error:nil];
			if ([attributes[NSFileSize] unsignedLongLongValue] == 0) {
				continue;
			}
			NSString *extension = name.pathExtension.lowercaseString;
			if ([@[@"mp3", @"m4a", @"m4b", @"m4r", @"aac", @"wav", @"aif", @"aiff", @"caf", @"flac"]
				 containsObject:extension]) {
				[files addObject:path];
			}
		}
	}
	if (files.count == 0) {
		if (error) {
			*error = [NSError errorWithDomain:@"com.musiccc.musicdrop.share" code:1
				userInfo:@{NSLocalizedDescriptionKey: @"No downloaded or imported songs to share yet."}];
		}
		return nil;
	}

	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0) {
		if (error) {
			*error = [NSError errorWithDomain:@"com.musiccc.musicdrop.share" code:2
				userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"socket failed: %s", strerror(errno)]}];
		}
		return nil;
	}
	int yes = 1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif

	struct sockaddr_in address;
	memset(&address, 0, sizeof(address));
	address.sin_family = AF_INET;
	address.sin_port = htons(45455);
	address.sin_addr.s_addr = htonl(INADDR_ANY);
	if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 8) != 0) {
		close(fd);
		if (error) {
			*error = [NSError errorWithDomain:@"com.musiccc.musicdrop.share" code:3
				userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"bind failed: %s", strerror(errno)]}];
		}
		return nil;
	}

	NSMutableDictionary<NSString *, NSString *> *routes = [NSMutableDictionary dictionary];
	NSMutableArray<NSString *> *titles = [NSMutableArray array];
	for (NSString *path in files) {
		NSString *token = [[[NSUUID UUID].UUIDString lowercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@""];
		routes[token] = path;
		[titles addObject:[NSString stringWithFormat:@"%@|%@", token, path.lastPathComponent]];
	}
	self.routes = [routes copy];
	self.titles = [titles copy];
	self.listenFD = fd;

	NSString *addressString = MDShareLANAddress();
	if (!addressString) {
		[self stopSharing];
		if (error) {
			*error = [NSError errorWithDomain:@"com.musiccc.musicdrop.share" code:4
				userInfo:@{NSLocalizedDescriptionKey: @"Could not find a Wi-Fi address."}];
		}
		return nil;
	}

	__weak MDShareServer *weakSelf = self;
	dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
		[weakSelf acceptLoop];
	});

	MDLog(@"Share: listening on 0.0.0.0:45455 with %lu tracks", (unsigned long)files.count);
	return [NSURL URLWithString:[NSString stringWithFormat:@"http://%@:45455/", addressString]];
}

- (void)stopSharing {
	if (_listenFD >= 0) {
		close(_listenFD);
		_listenFD = -1;
	}
	self.routes = nil;
	self.titles = nil;
}

- (void)acceptLoop {
	while (self->_listenFD >= 0) {
		int client = accept(self->_listenFD, NULL, NULL);
		if (client < 0) {
			if (errno == EINTR) {
				continue;
			}
			break;
		}
#ifdef SO_NOSIGPIPE
		int yes = 1;
		setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
		[self handleClient:client];
	}
}

- (void)handleClient:(int)fd {
	char request[8192] = {0};
	ssize_t total = recv(fd, request, sizeof(request) - 1, 0);
	if (total <= 0) {
		close(fd);
		return;
	}
	char method[16] = {0};
	char target[1024] = {0};
	if (sscanf(request, "%15s %1023s", method, target) != 2) {
		close(fd);
		return;
	}
	BOOL head = strcmp(method, "HEAD") == 0;
	NSString *path = [NSString stringWithUTF8String:target] ?: @"/";

	if ([path isEqualToString:@"/"] || [path isEqualToString:@"/index.html"]) {
		NSMutableString *html = [NSMutableString stringWithString:
			@"<!doctype html><meta name='viewport' content='width=device-width'>"
			@"<title>MusicDrop Share</title>"
			@"<style>body{font:17px -apple-system;background:#111;color:#fff;margin:0;padding:20px}"
			@"a{display:block;padding:14px;margin:8px 0;background:#222;border-radius:12px;color:#ff3b5c;text-decoration:none}</style>"
			@"<h2>MusicDrop Share</h2>"];
		for (NSString *entry in self.titles) {
			NSArray<NSString *> *parts = [entry componentsSeparatedByString:@"|"];
			if (parts.count != 2) {
				continue;
			}
			[html appendFormat:@"<a href='/%@'>%@</a>", parts[0], parts[1]];
		}
		MDShareSend(fd, @"200 OK", @"text/html; charset=utf-8", [html dataUsingEncoding:NSUTF8StringEncoding], head);
		close(fd);
		return;
	}

	NSString *token = [[path stringByReplacingOccurrencesOfString:@"/" withString:@""]
		componentsSeparatedByString:@"."].firstObject;
	NSString *filePath = token.length > 0 ? self.routes[token] : nil;
	if (!filePath) {
		MDShareSend(fd, @"404 Not Found", @"text/plain", [@"Not found" dataUsingEncoding:NSUTF8StringEncoding], head);
		close(fd);
		return;
	}

	FILE *file = fopen(filePath.UTF8String, "rb");
	if (!file) {
		MDShareSend(fd, @"404 Not Found", @"text/plain", [@"Not found" dataUsingEncoding:NSUTF8StringEncoding], head);
		close(fd);
		return;
	}
	fseek(file, 0, SEEK_END);
	long size = ftell(file);
	fseek(file, 0, SEEK_SET);
	NSString *header = [NSString stringWithFormat:
		@"HTTP/1.1 200 OK\r\nContent-Type: %@\r\nContent-Length: %ld\r\n"
		@"Accept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\n"
		@"Cache-Control: no-store\r\nConnection: close\r\n\r\n",
		MDShareMimeType(filePath), size];
	MDShareSendAll(fd, header.UTF8String, header.length);
	if (!head) {
		char buffer[65536];
		size_t count;
		while ((count = fread(buffer, 1, sizeof(buffer), file)) > 0) {
			if (!MDShareSendAll(fd, buffer, count)) {
				break;
			}
		}
	}
	fclose(file);
	close(fd);
}

@end
