#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Declare DPI awareness BEFORE creating the window. Without this,
  // Windows DPI-virtualizes the app: on a 150%-scaled display the
  // 1280x720 window was scaled to 1920x1080 and ran off the right and
  // bottom edges, cutting off the AI panel. With awareness on, the
  // window stays exactly 1280x720 and GetSystemMetrics returns the
  // true screen size, so the centering math below is correct.
#if defined(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
  if (!::SetProcessDpiAwarenessContext(
          DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)) {
    ::SetProcessDPIAware();
  }
#else
  ::SetProcessDPIAware();
#endif

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  // Win32Window::Create takes origin/size in LOGICAL pixels and scales
  // them by the monitor DPI factor (x1.5 at 150% scaling). The screen
  // size from GetSystemMetrics is physical (this process is DPI-aware,
  // see above), so convert it back to logical pixels first - otherwise
  // the origin is computed for a 1280-wide window but the window is
  // created 1920 wide, and it runs off the right/bottom edges. (Seen
  // on the laptop before this fix: 1920x1080 window at (480,360) on a
  // 1920x1200 screen, AI panel cut off.)
  const int winW = 1280;
  const int winH = 720;
  const HMONITOR monitor =
      ::MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY);
  const double scale = FlutterDesktopGetDpiForMonitor(monitor) / 96.0;
  const int logScreenW =
      static_cast<int>(::GetSystemMetrics(SM_CXSCREEN) / scale);
  const int logScreenH =
      static_cast<int>(::GetSystemMetrics(SM_CYSCREEN) / scale);
  Win32Window::Point origin(
      logScreenW >= winW ? (logScreenW - winW) / 2 : 10,
      logScreenH >= winH ? (logScreenH - winH) / 2 : 10);
  Win32Window::Size size(winW, winH);
  if (!window.Create(L"ai_cheat_engine", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
