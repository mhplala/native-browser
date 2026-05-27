// app:// CEF scheme handler.
//
// Serves static resources bundled in Contents/Resources/. The only URL
// presently routed is app://newtab → newtab.html (+ newtab.css via
// app://newtab/style.css).

#pragma once

#include "include/cef_scheme.h"

class AppSchemeHandlerFactory final : public CefSchemeHandlerFactory {
public:
    AppSchemeHandlerFactory() = default;

    CefRefPtr<CefResourceHandler> Create(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        const CefString& scheme_name,
        CefRefPtr<CefRequest> request) override;

private:
    IMPLEMENT_REFCOUNTING(AppSchemeHandlerFactory);
};
