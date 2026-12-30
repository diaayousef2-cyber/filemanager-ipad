"""Small offline desktop front end. The worker never touches Tk widgets."""
from pathlib import Path
import queue
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import json

from recover import RecoveryError, catalog_version, find_passcode, native_path, normalize_passcode, recover


def main(self_test=False):
    root = tk.Tk()
    if self_test:
        root.withdraw()
        # Exercise the packaged native crypto backend as well as Tcl/Tk imports.
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
        cipher, nonce = AESGCM(bytes(32)), bytes(12)
        assert cipher.decrypt(nonce, cipher.encrypt(nonce, b"packaging test", None), None) == b"packaging test"
    root.title("File Manager • Vault Recovery")
    root.geometry("680x440")
    root.minsize(600, 420)
    root.configure(bg="#101522")
    style = ttk.Style(root)
    style.theme_use("clam")
    style.configure("TFrame", background="#101522")
    style.configure("TLabel", background="#101522", foreground="#E7ECFA", font=("Segoe UI", 10))
    style.configure("Title.TLabel", font=("Segoe UI", 22, "bold"))
    frame = ttk.Frame(root, padding=28)
    frame.pack(fill="both", expand=True)
    ttk.Label(frame, text="Your files. Recovered.", style="Title.TLabel").pack(anchor="w")
    ttk.Label(frame, text="Offline recovery from an Index backup. The encrypted original stays intact.").pack(anchor="w", pady=(8, 22))
    source, output, password = tk.StringVar(), tk.StringVar(), tk.StringVar()
    controls = []
    for title, value, chooser in [
        ("Backup Index folder", source, lambda: filedialog.askdirectory(title="Choose backed-up Index folder")),
        ("New unencrypted output folder", output, lambda: filedialog.asksaveasfilename(title="Name a NEW output folder", initialfile="Recovered File Manager", confirmoverwrite=False))]:
        ttk.Label(frame, text=title).pack(anchor="w")
        row = ttk.Frame(frame); row.pack(fill="x", pady=(5, 14))
        entry = ttk.Entry(row, textvariable=value); entry.pack(side="left", fill="x", expand=True); controls.append(entry)
        def choose(target=value, dialog=chooser):
            result = dialog()
            if result: target.set(result)
        button = ttk.Button(row, text="Choose…", command=choose); button.pack(side="right", padx=(8, 0)); controls.append(button)
    ttk.Label(frame, text="Passcode of the private library (an older backup asks for its passphrase)").pack(anchor="w")
    secret_row = ttk.Frame(frame); secret_row.pack(fill="x", pady=(5, 12))
    secret = ttk.Entry(secret_row, textvariable=password, show="•", font=("Segoe UI", 12)); secret.pack(side="left", fill="x", expand=True); controls.append(secret)
    bar = ttk.Progressbar(frame, maximum=1); bar.pack(fill="x", pady=(0, 10))
    status = ttk.Label(frame, text="Output contains ordinary, unencrypted files. Keep it somewhere safe.", wraplength=610); status.pack(anchor="w")
    events, cancel, running = queue.Queue(), threading.Event(), False
    row = ttk.Frame(frame); row.pack(fill="x", pady=(16, 0))
    def start():
        nonlocal running
        if not source.get() or not output.get() or not password.get():
            messagebox.showerror("Missing information", "Choose the backup and a new output folder, then enter the passcode."); return
        try:
            if catalog_version(native_path(source.get())) == 2:
                normalize_passcode(password.get())  # typing mistakes are reported before any work
        except (RecoveryError, OSError) as error:
            messagebox.showerror("Check the passcode", str(error)); return
        if not messagebox.askokcancel("Create decrypted files?", "The new output folder will contain unencrypted copies of every file. Your encrypted backup will remain unchanged."):
            return
        src, dst, key = source.get(), output.get(), password.get()
        password.set(""); cancel.clear(); running = True
        for control in controls: control.configure(state="disabled")
        go.configure(state="disabled"); stop.configure(state="normal"); status.configure(text="Verifying backup…")
        def work():
            try:
                recover(Path(src), Path(dst), key, lambda text, done, total: events.put(("progress", text, done, total)), cancel.is_set)
                events.put(("done", dst))
            except Exception as error:
                events.put(("error", str(error) or "Incorrect passcode or damaged backup."))
        threading.Thread(target=work, daemon=True).start()
    def search():
        nonlocal running
        if not source.get():
            messagebox.showerror("Missing information", "Choose the backup's Index folder first."); return
        if not messagebox.askokcancel("Find the passcode?", "Every 4, 5 and 6 digit passcode is tried on all processor cores, shortest first. "
                                      "A 4-digit passcode is usually found within minutes; 6 digits can take several hours. You can cancel at any time."):
            return
        src = source.get(); cancel.clear(); running = True
        for control in controls: control.configure(state="disabled")
        go.configure(state="disabled"); stop.configure(state="normal"); status.configure(text="Trying passcodes…")
        def work():
            try:
                found = find_passcode(Path(src), lambda done, total: events.put(("searching", done, total)), cancel.is_set)
                events.put(("found", found))
            except Exception as error:
                events.put(("error", str(error) or "The passcode could not be searched."))
        threading.Thread(target=work, daemon=True).start()
    finder = ttk.Button(secret_row, text="Forgot it? Find Passcode", command=search); finder.pack(side="right", padx=(8, 0)); controls.append(finder)
    go = ttk.Button(row, text="Verify and recover", command=start); go.pack(side="right")
    stop = ttk.Button(row, text="Cancel", state="disabled", command=cancel.set); stop.pack(side="right", padx=10)
    def drain():
        nonlocal running
        latest = None
        while True:
            try: event = events.get_nowait()
            except queue.Empty: break
            if event[0] in ("progress", "searching"): latest = event
            else:
                running = False
                for control in controls: control.configure(state="normal")
                go.configure(state="normal"); stop.configure(state="disabled")
                if event[0] == "done":
                    bar["value"] = 1
                    text = "Recovered to " + event[1]
                    try:
                        report = json.loads((Path(event[1]) / "recovery-map.json").read_text(encoding="utf-8"))
                        for warning in report.get("warnings", []):
                            text += "\n" + warning
                        problems = report.get("problems", [])
                        unnamed = sum(1 for entry in report.get("files", []) if entry.get("withoutRecord"))
                        if problems:
                            text += f"\n{len(problems)} damaged file(s) were saved with their intact parts or listed in recovery-map.json."
                        pages = sum(1 for entry in report.get("files", []) if entry.get("readingList") and entry["recoveredPath"] not in problems)
                        if pages:
                            text += f"\n{pages} saved web page(s) are in “Reading List”."
                        if unnamed:
                            text += f"\n{unnamed} file(s) without a name are in “Recovered Without Names”."
                    except (OSError, ValueError):
                        pass
                    status.configure(text=text)
                elif event[0] == "found":
                    bar["value"] = 1
                    if event[1]:
                        password.set(event[1]); secret.configure(show="")
                        status.configure(text="Found the passcode: " + event[1] + ". It is filled in; choose an output folder and recover.")
                    else:
                        status.configure(text="No 4 to 6 digit passcode opens this library. Check that you chose the right Index folder.")
                else:
                    status.configure(text=event[1]); messagebox.showerror("Recovery stopped", event[1])
        if latest and running:
            if latest[0] == "searching":
                _, done, total = latest
                bar["value"] = done / total if total else 0
                status.configure(text=f"Tried {done:,} of {total:,} passcodes…")
            else:
                _, text, done, total = latest
                bar["value"] = done / total if total else 0
                status.configure(text=f"{text}: {done / 1_048_576:,.1f} / {total / 1_048_576:,.1f} MB")
        root.after(100, drain)
    def close():
        if running:
            cancel.set(); status.configure(text="Cancelling safely… wait for recovery to stop before closing.")
        else: root.destroy()
    root.protocol("WM_DELETE_WINDOW", close)
    if self_test: root.after(250, root.destroy)
    drain(); root.mainloop()


if __name__ == "__main__":
    import multiprocessing
    import sys
    # The passcode finder starts worker processes; a frozen executable needs this first.
    multiprocessing.freeze_support()
    main(self_test="--self-test" in sys.argv[1:])
