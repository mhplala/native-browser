#import "AppSchemeHandler.h"

#import <Cocoa/Cocoa.h>

#include <atomic>
#include <string>

namespace {

NSData *LoadBundleResource(NSString *name, NSString *type) {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:type];
    if (!path) return nil;
    return [NSData dataWithContentsOfFile:path];
}

/// Maps an app:// path component to (resource name, ext, mime-type).
/// false result → 404.
struct Route { NSString *name; NSString *type; NSString *mime; };

bool RouteFor(NSString *path, Route &out) {
    if ([path isEqualToString:@"/"] || [path isEqualToString:@""]) {
        // app://newtab → index. SetMimeType takes the MIME type ALONE; do
        // not include charset here or Chromium falls back to text/plain
        // (visible symptom: HTML source rendered as text). Charset goes in
        // the Content-Type header below.
        out = { @"newtab", @"html", @"text/html" };
        return true;
    }
    if ([path isEqualToString:@"/style.css"]) {
        out = { @"newtab", @"css", @"text/css" };
        return true;
    }
    return false;
}

/// Read a snapshot JSON file Swift keeps refreshed under
/// `Application Support/NativeBrowser/`. Falls back to `[]` so the page can
/// always render an empty-state if the file isn't there yet.
NSData *LoadSnapshotJSON(NSString *filename) {
    NSURL *appSupport = [[NSFileManager defaultManager]
        URLForDirectory:NSApplicationSupportDirectory
               inDomain:NSUserDomainMask
      appropriateForURL:nil
                 create:NO
                  error:nil];
    if (!appSupport) return [@"[]" dataUsingEncoding:NSUTF8StringEncoding];
    NSURL *file = [[appSupport URLByAppendingPathComponent:@"NativeBrowser" isDirectory:YES]
                                  URLByAppendingPathComponent:filename];
    NSData *data = [NSData dataWithContentsOfURL:file];
    return data ?: [@"[]" dataUsingEncoding:NSUTF8StringEncoding];
}

class StaticResourceHandler final : public CefResourceHandler {
public:
    StaticResourceHandler(NSData *data, NSString *mime)
        : data_(data), mime_(mime), offset_(0) {}

    bool Open(CefRefPtr<CefRequest> request, bool &handle_request, CefRefPtr<CefCallback> callback) override {
        handle_request = true;
        return true;
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response,
                            int64_t &response_length,
                            CefString &redirectUrl) override {
        if (data_ == nil) {
            response->SetStatus(404);
            response->SetStatusText("Not Found");
            response_length = 0;
            return;
        }
        response->SetStatus(200);
        response->SetStatusText("OK");
        response->SetMimeType([mime_ UTF8String]);
        response_length = (int64_t)data_.length;

        CefResponse::HeaderMap headers;
        headers.insert({"Cache-Control", "no-store"});
        response->SetHeaderMap(headers);
    }

    bool Read(void *data_out, int bytes_to_read, int &bytes_read,
              CefRefPtr<CefResourceReadCallback> callback) override {
        if (data_ == nil || offset_ >= (int64_t)data_.length) {
            bytes_read = 0;
            return false;
        }
        int64_t remaining = (int64_t)data_.length - offset_;
        int64_t chunk = std::min<int64_t>(bytes_to_read, remaining);
        memcpy(data_out, (const uint8_t *)data_.bytes + offset_, (size_t)chunk);
        offset_ += chunk;
        bytes_read = (int)chunk;
        return true;
    }

    void Cancel() override {}

private:
    NSData *data_;
    NSString *mime_;
    std::atomic<int64_t> offset_;

    IMPLEMENT_REFCOUNTING(StaticResourceHandler);
};

}  // namespace

CefRefPtr<CefResourceHandler> AppSchemeHandlerFactory::Create(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    const CefString& scheme_name,
    CefRefPtr<CefRequest> request) {
    std::string urlStr = request->GetURL().ToString();
    NSString *urlString = [NSString stringWithUTF8String:urlStr.c_str()];
    NSURL *url = [NSURL URLWithString:urlString];

    NSString *host = url.host ?: @"";
    NSString *path = url.path ?: @"";
    NSLog(@"[scheme] %@ host=%@ path=%@", urlString, host, path);

    if (![host isEqualToString:@"newtab"]) {
        return new StaticResourceHandler(nil, @"text/plain");
    }

    // Dynamic endpoints: each Swift store (History / Bookmarks / ReadLater)
    // writes a JSON snapshot file on every mutation. The newtab page fetches
    // these to render its real-data sections.
    if ([path isEqualToString:@"/history.json"]) {
        NSData *d = LoadSnapshotJSON(@"newtab-recent.json");
        NSLog(@"[scheme] → history.json %lu bytes", (unsigned long)d.length);
        return new StaticResourceHandler(d, @"application/json");
    }
    if ([path isEqualToString:@"/bookmarks.json"]) {
        NSData *d = LoadSnapshotJSON(@"bookmarks.json");
        NSLog(@"[scheme] → bookmarks.json %lu bytes", (unsigned long)d.length);
        return new StaticResourceHandler(d, @"application/json");
    }
    if ([path isEqualToString:@"/readlater.json"]) {
        NSData *d = LoadSnapshotJSON(@"readlater.json");
        NSLog(@"[scheme] → readlater.json %lu bytes", (unsigned long)d.length);
        return new StaticResourceHandler(d, @"application/json");
    }
    // Weather snapshot: WeatherStore writes a single object (not an array)
    // so use `null` as the empty-state instead of the LoadSnapshotJSON
    // default `[]`. Frontend treats null as "no data yet" and renders the
    // authorization prompt chip.
    if ([path isEqualToString:@"/weather.json"]) {
        NSURL *appSupport = [[NSFileManager defaultManager]
            URLForDirectory:NSApplicationSupportDirectory
                   inDomain:NSUserDomainMask
          appropriateForURL:nil
                     create:NO
                      error:nil];
        NSData *d = nil;
        if (appSupport) {
            NSURL *file = [[appSupport URLByAppendingPathComponent:@"NativeBrowser" isDirectory:YES]
                                           URLByAppendingPathComponent:@"weather.json"];
            d = [NSData dataWithContentsOfURL:file];
        }
        if (!d) d = [@"null" dataUsingEncoding:NSUTF8StringEncoding];
        NSLog(@"[scheme] → weather.json %lu bytes", (unsigned long)d.length);
        return new StaticResourceHandler(d, @"application/json");
    }

    // Mutation endpoints — page hits these via fetch() with a `url` query
    // param. Scheme handler runs on the CEF IO thread, so we just post a
    // NotificationCenter event with the target URL and let the controller
    // (on main) do the SQLite work. Reply 200 with `{ok:true}` so JS knows
    // it can refresh its list.
    // Weather refresh: notify the controller to call WeatherStore.forceRefresh
    // (Swift async on main; we can't await it from here on the IO thread).
    // Frontend then re-fetches /weather.json once the controller has updated
    // the snapshot file on disk.
    if ([path isEqualToString:@"/weather/refresh"]) {
        NSLog(@"[scheme] → NBRefreshWeather");
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"NBRefreshWeather" object:nil userInfo:nil];
        NSData *ok = [@"{\"ok\":true}" dataUsingEncoding:NSUTF8StringEncoding];
        return new StaticResourceHandler(ok, @"application/json");
    }

    if ([path isEqualToString:@"/delete-bookmark"] ||
        [path isEqualToString:@"/delete-readlater"] ||
        [path isEqualToString:@"/toggle-readlater"]) {
        // Pull `url=` out of the query string.
        NSURLComponents *cmps = [NSURLComponents componentsWithURL:url
                                          resolvingAgainstBaseURL:NO];
        NSString *target = nil;
        for (NSURLQueryItem *q in cmps.queryItems) {
            if ([q.name isEqualToString:@"url"]) { target = q.value; break; }
        }
        NSString *event = nil;
        if ([path isEqualToString:@"/delete-bookmark"])  event = @"NBDeleteBookmark";
        else if ([path isEqualToString:@"/delete-readlater"]) event = @"NBDeleteReadLater";
        else event = @"NBToggleReadLater";
        if (target && event) {
            NSLog(@"[scheme] → %@ url=%@", event, target);
            [[NSNotificationCenter defaultCenter]
                postNotificationName:event object:nil userInfo:@{@"url": target}];
        }
        NSData *ok = [@"{\"ok\":true}" dataUsingEncoding:NSUTF8StringEncoding];
        return new StaticResourceHandler(ok, @"application/json");
    }

    Route route{};
    if (!RouteFor(path, route)) {
        return new StaticResourceHandler(nil, @"text/plain");
    }

    NSData *data = LoadBundleResource(route.name, route.type);
    return new StaticResourceHandler(data, route.mime);
}
