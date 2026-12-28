"""Bridge tests against a real headless Godot editor in a throwaway project. Python 3 only, no packages:

    GODOT=/path/to/godot python3 tests/test_bridge.py
"""

import functools
import http.client
import http.server
import io
import json
import os
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PLUGIN = REPO / "meshy-godot-plugin"
GODOT = os.environ.get("GODOT", "godot")
MESHY = {"Origin": "https://www.meshy.ai"}
BROKEN_GLB = b"glTF" + b"\0" * 32


def make_glb(animations=()):
    """A skinned triangle on root > hips, with one hips movement per animation."""
    blob, views, accessors = b"", [], []

    def accessor(fmt, component, kind, rows):
        nonlocal blob
        data = b"".join(struct.pack(fmt, *row) for row in rows)
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(data)})
        limits = {"min": [min(c) for c in zip(*rows)], "max": [max(c) for c in zip(*rows)]}
        accessors.append(
            {"bufferView": len(views) - 1, "componentType": component, "count": len(rows), "type": kind, **limits}
        )
        blob += data
        return len(accessors) - 1

    attributes = {
        "POSITION": accessor("<3f", 5126, "VEC3", [(0, 0, 0), (1, 0, 0), (0, 1, 0)]),
        "JOINTS_0": accessor("<4B", 5121, "VEC4", [(1, 0, 0, 0)] * 3),
        "WEIGHTS_0": accessor("<4f", 5126, "VEC4", [(1, 0, 0, 0)] * 3),
    }
    gltf = {
        "asset": {"version": "2.0"},
        "scene": 0,
        "scenes": [{"nodes": [0, 1]}],
        "nodes": [
            {"name": "Body", "mesh": 0, "skin": 0},
            {"name": "root", "children": [2]},
            {"name": "hips", "translation": [0, 1, 0]},
        ],
        "skins": [{"joints": [1, 2]}],
        "meshes": [{"primitives": [{"attributes": attributes}]}],
    }
    if animations:
        times = accessor("<f", 5126, "SCALAR", [(0,), (1,)])
        moves = accessor("<3f", 5126, "VEC3", [(0, 1, 0), (0, 2, 0)])
        gltf["animations"] = [
            {
                "name": name,
                "samplers": [{"input": times, "output": moves}],
                "channels": [{"sampler": 0, "target": {"node": 2, "path": "translation"}}],
            }
            for name in animations
        ]
    gltf.update(accessors=accessors, bufferViews=views, buffers=[{"byteLength": len(blob)}])
    text = json.dumps(gltf).encode()
    text += b" " * (-len(text) % 4)
    chunks = struct.pack("<I4s", len(text), b"JSON") + text + struct.pack("<I4s", len(blob), b"BIN\0") + blob
    return struct.pack("<4sII", b"glTF", 2, 12 + len(chunks)) + chunks


def make_zip(files):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as z:
        for name, data in files.items():
            z.writestr(name, data)
    return buffer.getvalue()


def wait_for(check, what, timeout=60):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if (value := check()) is not None:
            return value
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {what}")


class Files(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


class BridgeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        cls.addClassCleanup(temp.cleanup)
        cls.project, home, cls.models = (Path(temp.name, name) for name in ("project", "home", "models"))
        shutil.copytree(PLUGIN, cls.project / "addons" / "meshy-godot-plugin")
        shutil.copytree(REPO / "tests" / "probe", cls.project / "addons" / "probe")
        home.mkdir()
        cls.models.mkdir()
        plugins = ", ".join(f'"res://addons/{name}/plugin.cfg"' for name in ("meshy-godot-plugin", "probe"))
        (cls.project / "project.godot").write_text(
            f'config_version=5\n\n[application]\nconfig/name="Bridge test"\n\n[editor_plugins]\nenabled=PackedStringArray({plugins})\n'
        )

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Files, directory=cls.models))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cls.addClassCleanup(server.server_close)
        cls.addClassCleanup(server.shutdown)
        cls.model_url = f"http://127.0.0.1:{server.server_port}"

        with socket.create_server(("127.0.0.1", 0)) as free:
            cls.port = free.getsockname()[1]
        # Its own home and data folders keep the user's editor settings out of the test.
        folders = dict.fromkeys(("HOME", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"), str(home))
        cls.env = {**os.environ, **folders, "BRIDGE_PORT": str(cls.port)}
        cls.log = Path(temp.name, "godot.log")
        with cls.log.open("wb") as log:
            command = [GODOT, "--headless", "--editor", "--path", str(cls.project)]
            cls.godot = subprocess.Popen(command, env=cls.env, stdout=log, stderr=log)
        cls.addClassCleanup(cls.godot.wait)
        cls.addClassCleanup(cls.godot.terminate)

        def bridge_answers():
            try:
                return cls.request("GET", "/status")
            except OSError:
                return None

        wait_for(bridge_answers, "the bridge to start")

    @classmethod
    def request(cls, method, path, body=None, headers=MESHY):
        connection = http.client.HTTPConnection("127.0.0.1", cls.port, timeout=60)
        try:
            connection.request(method, path, None if body is None else json.dumps(body), headers)
            response = connection.getresponse()
            data = response.read()
            return response.status, json.loads(data) if data else None, response.headers
        finally:
            connection.close()

    def send(self, model, **fields):
        (self.models / "model").write_bytes(model)
        return self.request("POST", "/import", {"url": f"{self.model_url}/model", "name": "Fox", **fields})

    def result(self, import_id):
        code, result, _ = self.request("GET", f"/import_result?id={import_id}")
        self.assertEqual(code, 200)
        return result

    def finished(self, import_id):
        def poll():
            result = self.result(import_id)
            return result if result["status"] in ("ok", "error") else None

        return wait_for(poll, "the import to finish")

    def import_model(self, model, **fields):
        code, reply, _ = self.send(model, **fields)
        self.assertEqual((code, reply["status"]), (200, "ok"))
        self.assertRegex(reply["import_id"], r"^[0-9a-f]{32}$")
        return self.finished(reply["import_id"])

    def saved_models(self):
        """What the scene holds once it is saved and loaded again."""
        snapshot = self.project / "snapshot.json"
        snapshot.unlink(missing_ok=True)
        (self.project / "snapshot.request").touch()
        wait_for(lambda: snapshot.exists() or None, "a snapshot of the scene")
        return json.loads(snapshot.read_text())

    def test_status_reports_plugin_and_godot_version(self):
        _, status, _ = self.request("GET", "/status")
        self.assertIn(f'version="{status["plugin_version"]}"', (PLUGIN / "plugin.cfg").read_text())
        version = subprocess.run([GODOT, "--version"], capture_output=True, text=True).stdout
        self.assertTrue(version.startswith(status["version"].split("-")[0]), (version, status["version"]))
        self.assertEqual(self.request("GET", "/status?t=1")[:2], (200, status))

    def test_only_this_computer_can_connect(self):
        for host in ("localhost", "127.0.0.1"):
            with urllib.request.urlopen(f"http://{host}:{self.port}/status") as r:
                self.assertEqual(json.load(r)["dcc"], "godot")
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            try:
                probe.connect(("192.0.2.1", 9))  # sends nothing, only picks this computer's own address
            except OSError:
                self.skipTest("this computer has no network address")
            address = probe.getsockname()[0]
        with self.assertRaises(OSError):
            socket.create_connection((address, self.port), timeout=5)

    def test_all_animations_are_imported_and_reported(self):
        # Godot replaces ":" in names and cuts "_loop"; the names in the file are reported anyway.
        names = ["walk", "run_loop", "say: hi"]
        result = self.import_model(make_glb(names), name="All", animation_names=names)
        self.assertCountEqual(result.pop("imported_animations"), names)
        self.assertEqual(result, {"status": "ok", "imported_animation_count": 3, "expected_animation_count": 3})
        model = self.saved_models()["Meshy_All"]
        self.assertEqual(model["bones"], [["root", ""], ["hips", "root"]])
        self.assertEqual(len(model["animations"]), 3)
        self.assertLessEqual({"walk", "run_loop"}, set(model["animations"]))

    def test_similar_names_do_not_replace_each_other(self):
        names = ["Walk.Forward", "Walk._Forward", "RESET"]
        result = self.import_model(make_glb(names), name="Similar", animation_names=names)
        self.assertEqual(result["imported_animation_count"], 3)
        self.assertIn("RESET", result["imported_animations"])
        self.assertEqual(len(self.saved_models()["Meshy_Similar"]["animations"]), 3)

    def test_missing_animations_show_in_the_counts(self):
        cases = (
            (["walk"], ["walk", "run"], 1),
            (["walk", "jump"], ["walk", "run"], 1),  # "jump" does not make up for "run"
            (["walk", "rest"], ["walk"], 1),
            (["walk1"], ["walk2"], 0),
            (["walk", "walk1"], ["walk", "walk_cycle"], 1),  # Godot numbers from 2
            (["walk2"], ["walk/", "walk:"], 0),  # "walk" is not taken
        )
        for held, requested, count in cases:
            with self.subTest(held=held, requested=requested):
                result = self.import_model(make_glb(held), animation_names=requested)
                self.assertEqual((result["imported_animation_count"], result["expected_animation_count"]), (count, len(requested)))
                self.assertCountEqual(result["imported_animations"], held)

    def test_animations_godot_had_to_rename_still_count(self):
        for names in (["a/b", "a:b"], ["a/b", "a:b", "a_b"], ["walk", "walk"], ["run_loop", "run"], ["walk1", "walk1"]):
            with self.subTest(names):
                result = self.import_model(make_glb(names), animation_names=[*names, "jump"])
                self.assertEqual((result["imported_animation_count"], result["expected_animation_count"]), (len(names), len(names) + 1))

    def test_without_a_name_list_nothing_is_expected_or_removed(self):
        for i, fields in enumerate(({}, {"animation_names": None}, {"animation_names": "walk"}, {"animation_names": [1]})):
            with self.subTest(fields):
                result = self.import_model(make_glb(["rest"]), name=f"Old{i}", **fields)
                self.assertEqual(result, {"status": "ok", "imported_animations": ["rest"], "imported_animation_count": 1})
                self.assertEqual(self.saved_models()[f"Meshy_Old{i}"]["animations"], ["rest"])

    def test_empty_name_list_leaves_no_placeholder(self):
        result = self.import_model(make_glb(["rest"]), name="Rig", skeletal=True, animation_names=[])
        expected = {"status": "ok", "imported_animations": [], "imported_animation_count": 0, "expected_animation_count": 0}
        self.assertEqual(result, expected)
        model = self.saved_models()["Meshy_Rig"]
        self.assertEqual((model["animations"], len(model["bones"]), model["meshes"]), ([], 2, 1))

    def test_failed_imports_are_reported(self):
        for model in (BROKEN_GLB, make_zip({"readme.txt": b"no model"}), b"PK\x03\x04 truncated"):
            with self.subTest(model[:30]):
                result = self.import_model(model, name="Broken")
                self.assertEqual((result["status"], set(result)), ("error", {"status", "message"}))
        # The bridge is free again.
        self.assertEqual(self.import_model(make_glb())["status"], "ok")

    def test_second_import_waits_for_the_first_to_finish(self):
        if self.request("GET", "/status")[1]["version"].startswith("4.2"):
            self.skipTest("Godot 4.2 asks for an FBX converter in a dialog nobody can close here")
        # An unreadable FBX keeps the bridge busy for a while: it is retried for two seconds.
        _, first, _ = self.send(b"Kaydara FBX Binary  \0" + b"\0" * 64, name="First")
        self.assertEqual(self.send(make_glb(["run"]), name="Second")[0], 409)

        def accepted():
            code, reply, _ = self.send(make_glb(["run"]), name="Second")
            return reply if code == 200 else None

        second = wait_for(accepted, "the bridge to be free")
        # The second one was only accepted once the first had its result.
        self.assertEqual(self.result(first["import_id"])["status"], "error")
        self.assertEqual(self.finished(second["import_id"])["imported_animations"], ["run"])
        self.assertEqual(self.saved_models()["Meshy_Second"]["animations"], ["run"])

    def test_import_result_rejects_bad_requests(self):
        _, reply, _ = self.send(make_glb())
        path = f"/import_result?id={reply['import_id']}"
        self.finished(reply["import_id"])
        self.assertEqual(self.request("GET", path, headers={})[0], 200)
        self.assertEqual(self.request("GET", path)[2]["Access-Control-Allow-Origin"], MESHY["Origin"])
        code, _, headers = self.request("GET", path, headers={"Origin": "https://evil.example"})
        self.assertEqual((code, headers["Access-Control-Allow-Origin"]), (403, "https://www.meshy.ai"))
        self.assertEqual(self.request("GET", "/import_result")[0], 400)
        self.assertEqual(self.request("GET", "/import_result?id=../x")[0], 400)
        self.assertEqual(self.request("GET", "/import_result?id=" + "0" * 32)[0], 404)

    def test_preflight_is_answered_on_every_path(self):
        for path in ("/status", "/import", "/import_result?id=x"):
            code, _, headers = self.request("OPTIONS", path)
            self.assertEqual((code, headers["Access-Control-Allow-Headers"]), (200, "*"), path)

    def test_names_and_request_stay_out_of_the_log(self):
        for model in (make_glb(["secret_move"]), make_zip({"secret_move/secret_move.txt": b""})):
            self.import_model(model, url=f"{self.model_url}/model?secret=1", animation_names=["secret_move", "secret_gone"])
        self.assertNotIn("secret", self.log.read_text(errors="replace"))

    def test_results_are_kept_for_ten_minutes_and_32_imports(self):
        script = [GODOT, "--headless", "--script", str(REPO / "tests" / "test_import_results.gd")]
        run = subprocess.run([*script, "--", str(PLUGIN / "import_results.gd")], env=self.env, capture_output=True, text=True)
        self.assertIn("retention ok", run.stdout, run.stderr)


if __name__ == "__main__":
    unittest.main()
