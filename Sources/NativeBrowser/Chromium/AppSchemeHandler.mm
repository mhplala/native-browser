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

    if (![host isEqualToString:@"newtab"]) {
        return new StaticResourceHandler(nil, @"text/plain");
    }

    // Dynamic endpoints: each Swift store (History / Bookmarks / ReadLater)
    // writes a JSON snapshot file on every mutation. The newtab page fetches
    // these to render its real-data sections.
    if ([path isEqualToString:@"/history.json"]) {
        return new StaticResourceHandler(LoadSnapshotJSON(@"newtab-recent.json"),
                                         @"application/json");
    }
    if ([path isEqualToString:@"/bookmarks.json"]) {
        return new StaticResourceHandler(LoadSnapshotJSON(@"bookmarks.json"),
                                         @"application/json");
    }
    if ([path isEqualToString:@"/readlater.json"]) {
        return new StaticResourceHandler(LoadSnapshotJSON(@"readlater.json"),
                                         @"application/json");
    }

    Route route{};
    if (!RouteFor(path, route)) {
        return new StaticResourceHandler(nil, @"text/plain");
    }

    NSData *data = LoadBundleResource(route.name, route.type);
    return new StaticResourceHandler(data, route.mime);
}
