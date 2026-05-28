#include "include/cef_app.h"
#include "include/cef_command_line.h"
#include "include/cef_scheme.h"
#include "include/wrapper/cef_library_loader.h"

// Chrome runtime requires non-zygote / non-GPU subprocesses to carry a
// `--lang=` switch. Chromium does not always propagate it from the main
// process, so we defensively inject it on the helper side as well.
//
// Also: OnRegisterCustomSchemes MUST be called identically in every
// process (browser + helpers) — otherwise the NetworkService running in
// a utility process rejects every URLLoader-factory creation message
// with VALIDATION_ERROR_DESERIALIZATION_FAILED on
// network.mojom.NetworkContext, and all HTTP/HTTPS loads silently fail.
// Symptom: only the cached app://newtab page (served by the scheme
// handler, which bypasses the network service) renders; everything else
// shows blank. Keep this list in sync with CEFBridge.mm's
// NativeBrowserCEFApp::OnRegisterCustomSchemes.
class NativeBrowserHelperApp : public CefApp {
public:
    NativeBrowserHelperApp() = default;

    void OnBeforeCommandLineProcessing(
        const CefString& process_type,
        CefRefPtr<CefCommandLine> command_line) override {
        if (!command_line->HasSwitch("lang")) {
            command_line->AppendSwitchWithValue("lang", "en-US");
        }
    }

    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        // Must mirror the flags in CEFBridge.mm exactly — both processes
        // need to agree on the scheme's options or the helper falls back
        // to default (non-fetchable) handling.
        registrar->AddCustomScheme(
            "app",
            CEF_SCHEME_OPTION_STANDARD |
            CEF_SCHEME_OPTION_SECURE |
            CEF_SCHEME_OPTION_CORS_ENABLED |
            CEF_SCHEME_OPTION_FETCH_ENABLED);
    }

private:
    IMPLEMENT_REFCOUNTING(NativeBrowserHelperApp);
};

int main(int argc, char* argv[]) {
    CefScopedLibraryLoader library_loader;
    if (!library_loader.LoadInHelper()) {
        return 1;
    }

    CefMainArgs main_args(argc, argv);
    CefRefPtr<CefApp> app = new NativeBrowserHelperApp();
    return CefExecuteProcess(main_args, app, nullptr);
}
