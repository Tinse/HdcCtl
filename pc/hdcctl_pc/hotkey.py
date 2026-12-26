"""Optional Windows Ctrl+Alt+F10 global stop. No keyboard event recording."""
import os
import threading


class StopHotkey:
    def __init__(self, callback):
        self.callback, self.thread_id = callback, None
        self.available, self.ready = False, threading.Event()

    def start(self):
        if os.name != 'nt':
            return False
        threading.Thread(target=self._run, daemon=True, name='pc-stop-hotkey').start()
        self.ready.wait(2)
        return self.available

    def _run(self):
        import ctypes
        from ctypes import wintypes
        user32, kernel32 = ctypes.windll.user32, ctypes.windll.kernel32
        self.thread_id = kernel32.GetCurrentThreadId()
        self.available = bool(user32.RegisterHotKey(None, 1, 0x4000 | 0x0001 | 0x0002, 0x79))
        self.ready.set()
        if not self.available:
            return
        msg = wintypes.MSG()
        try:
            while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
                if msg.message == 0x0312:
                    self.callback()
        finally:
            user32.UnregisterHotKey(None, 1)

    def close(self):
        if self.thread_id:
            import ctypes
            ctypes.windll.user32.PostThreadMessageW(self.thread_id, 0x0012, 0, 0)
