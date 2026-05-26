#include "include/cef_app.h"
#include "include/cef_command_line.h"
#include "include/wrapper/cef_library_loader.h"

// Chrome runtime requires non-zygote / non-GPU subprocesses to carry a
// `--lang=` switch. Chromium does not always propagate it from the main
// process, so we defensively inject it on the helper side as well.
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
