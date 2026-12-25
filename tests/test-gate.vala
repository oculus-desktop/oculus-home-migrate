// SPDX-License-Identifier: GPL-3.0-or-later
// When a home is migrated, when the person is asked, and what a resumed or refused one does.

class Fake : Migrate.Host {
    public string storage = "luks";
    public bool encrypted = true;
    public bool[] power = { true };
    int looked = 0;
    public string[] calls = {};

    public override Migrate.Result run (string[] argv, string? password = null) throws MigrateError {
        calls += argv[0] + " " + argv[1];
        var result = new Migrate.Result ();
        result.status = argv[0] == "homectl" ? 1 : 0;  // the stand-in homectl opens nothing
        return result;
    }

    public override bool password_opens (string user, string password) {
        return password == "right";
    }

    public override void record_storage (Migrate.Paths paths, out string? kind, out string? fstype) {
        kind = storage;
        fstype = "btrfs";
    }

    public override bool has_record (Migrate.Paths paths) {
        return true;
    }

    public override bool on_mains_power () {
        return power[int.min (looked++, power.length - 1)];
    }

    public override string home_filesystem () {
        return "btrfs";
    }

    public override bool system_disk_encrypted () {
        return encrypted;
    }
}

string serve (Fake host, string password, string[] answers = {}) {
    string[] replies = {};
    var next = 0;
    var directory = "/nonexistent-state";
    Migrate.Say say = (line) => { replies += line; };
    var migration = new Migrate.Migration (host, new Migrate.Paths ("ann", directory, directory), say);
    migration.serve (password, () => { return next < answers.length ? answers[next++] : ""; });
    return string.joinv ("|", replies);
}

// A homed that keeps count: what it is told, and whether it still knows the account
class Homed : Migrate.Host {
    public string[] calls = {};
    public string[] broken = {};
    public bool registered = true;
    public string storage = "luks";

    public override Migrate.Result run (string[] argv, string? password = null) throws MigrateError {
        var words = argv[0] + " " + argv[1];
        calls += words;
        var result = new Migrate.Result ();
        if (words in broken) {
            result.status = 1;
            result.errors = "refused\n";
        } else if (words == "homectl unregister") {
            registered = false;
        } else if (words == "homectl adopt") {
            registered = true;
            storage = "subvolume";
        }
        return result;
    }

    public override bool password_opens (string user, string password) {
        return password == "right";
    }

    public override bool has_record (Migrate.Paths paths) {
        return registered;
    }

    public override void record_storage (Migrate.Paths paths, out string? kind, out string? fstype) {
        kind = storage;
        fstype = "btrfs";
    }
}

// Every path the migration renames or deletes, inside a temporary folder
Migrate.Paths in_temporary (string? phase) {
    try {
        var root = DirUtils.make_tmp ("home-migrate-XXXXXX");
        var paths = new Migrate.Paths ("ann", root, root);
        paths.image = root + "/ann.home";
        paths.old_image = root + "/.ann.home.migrated";
        paths.staging = root + "/.ann.migrating";
        paths.home = root + "/ann.homedir";
        if (phase != null)
            FileUtils.set_contents (paths.state, "{\"phase\": \"%s\"}".printf (phase));
        return paths;
    } catch (Error e) {
        error (e.message);
    }
}

void touch (string path) {
    try {
        FileUtils.set_contents (path, "image");
    } catch (FileError e) {
        error (e.message);
    }
}

string serve_at (Migrate.Host host, Migrate.Paths paths, string password) {
    string[] replies = {};
    Migrate.Say say = (line) => { replies += line; };
    new Migrate.Migration (host, paths, say).serve (password, () => "skip");
    return string.joinv ("|", replies);
}

// Answers homectl inspect with one record
class Inspect : Migrate.Host {
    public string output = "";
    public int status = 0;

    public override Migrate.Result run (string[] argv, string? password = null) throws MigrateError {
        var result = new Migrate.Result ();
        result.output = output;
        result.status = status;
        return result;
    }
}

void add_switch_tests () {
    Test.add_func ("/switch/moves-the-new-home-into-place-and-adopts-it", () => {
        var paths = in_temporary ("switch");
        touch (paths.image);
        DirUtils.create (paths.staging, 0700);
        var host = new Homed ();
        Migrate.Say say = (line) => {};
        var migration = new Migrate.Migration (host, paths, say);
        try {
            migration.switch_over ();
            assert_cmpstr (migration.phase (), CompareOperator.EQ, "verify");
        } catch (MigrateError e) {
            error (e.message);
        }
        assert_false (FileUtils.test (paths.image, FileTest.EXISTS));
        assert_true (FileUtils.test (paths.old_image, FileTest.EXISTS));
        assert_true (FileUtils.test (paths.home, FileTest.IS_DIR));
        assert_cmpstr (string.joinv (",", host.calls), CompareOperator.EQ,
                       "homectl deactivate,restorecon -F,homectl unregister,homectl adopt");
    });
    Test.add_func ("/switch/a-failed-unregister-keeps-the-phase", () => {
        var paths = in_temporary ("switch");
        var host = new Homed ();
        host.broken = { "homectl unregister" };
        assert_cmpstr (serve_at (host, paths, "right"), CompareOperator.EQ,
                       "state finishing|stopped Something went wrong. The details are in the system log.");
        assert_false ("homectl adopt" in host.calls);
        string state;
        try {
            FileUtils.get_contents (paths.state, out state);
        } catch (FileError e) {
            error (e.message);
        }
        assert_true ("switch" in state);
    });
    Test.add_func ("/verify/the-old-image-goes-only-after-the-home-opened", () => {
        var paths = in_temporary ("verify");
        touch (paths.old_image);
        var host = new Homed ();
        host.broken = { "homectl activate" };
        assert_cmpstr (serve_at (host, paths, "right"), CompareOperator.EQ,
                       "state finishing|stopped Something went wrong. The details are in the system log.");
        assert_true (FileUtils.test (paths.old_image, FileTest.EXISTS));
        host.broken = {};
        assert_cmpstr (serve_at (host, paths, "right"), CompareOperator.EQ, "state finishing|ok");
        assert_false (FileUtils.test (paths.old_image, FileTest.EXISTS));
        assert_false (FileUtils.test (paths.state, FileTest.EXISTS));
    });
    Test.add_func ("/verify/a-wrong-password-deletes-nothing", () => {
        var paths = in_temporary ("verify");
        touch (paths.old_image);
        var host = new Homed ();
        assert_cmpstr (serve_at (host, paths, "wrong"), CompareOperator.EQ, "state finishing|skip");
        assert_true (FileUtils.test (paths.old_image, FileTest.EXISTS));
        assert_cmpint (host.calls.length, CompareOperator.EQ, 1);  // only the deactivate
    });
    Test.add_func ("/state/unreadable-state-is-not-signed-into", () => {
        var paths = in_temporary (null);
        try {
            FileUtils.set_contents (paths.state, "not json");
        } catch (FileError e) {
            error (e.message);
        }
        var host = new Homed ();
        assert_cmpstr (serve_at (host, paths, "right"), CompareOperator.EQ,
                       "stopped Something went wrong. The details are in the system log.");
        assert_cmpint (host.calls.length, CompareOperator.EQ, 0);
    });
}

void add_host_tests () {
    Test.add_func ("/host/record-prefers-what-is-bound-to-this-machine", () => {
        var host = new Inspect ();
        var paths = new Migrate.Paths ("ann", "/nonexistent", "/nonexistent");
        string? storage, fstype;
        try {
            host.output = """{"storage": "directory", "fileSystemType": "ext4",
                "perMachine": [{"storage": "cifs"}],
                "binding": {"abc": {"storage": "luks"}},
                "status": {"abc": {"fileSystemType": "btrfs"}}}""";
            host.record_storage (paths, out storage, out fstype);
            assert_cmpstr (storage, CompareOperator.EQ, "luks");
            assert_cmpstr (fstype, CompareOperator.EQ, "btrfs");

            host.output = """{"storage": "luks", "perMachine": [{"fileSystemType": "xfs"}]}""";
            host.record_storage (paths, out storage, out fstype);
            assert_cmpstr (storage, CompareOperator.EQ, "luks");
            assert_cmpstr (fstype, CompareOperator.EQ, "xfs");

            host.status = 1;
            host.record_storage (paths, out storage, out fstype);
            assert_null (storage);
            assert_null (fstype);
        } catch (MigrateError e) {
            error (e.message);
        }
        host.status = 0;
        host.output = "garbage";
        try {
            host.record_storage (paths, out storage, out fstype);
            assert_not_reached ();
        } catch (MigrateError e) {
            assert_true (e is MigrateError.FAILED);
        }
    });
    Test.add_func ("/host/the-password-reaches-only-the-environment", () => {
        var host = new Migrate.Host ();
        try {
            var result = host.run ({ "sh", "-c", "printf %s \"$PASSWORD\"; cat" }, "secret");
            assert_cmpstr (result.output, CompareOperator.EQ, "secret");
            assert_cmpint (result.status, CompareOperator.EQ, 0);
            host.must ({ "sh", "-c", "echo broke >&2; exit 3" });
            assert_not_reached ();
        } catch (MigrateError e) {
            assert_cmpstr (e.message, CompareOperator.EQ, "sh -c echo broke >&2; exit 3: broke");
        }
    });
    Test.add_func ("/host/homectl-never-prompts", () => {
        try {
            var bin = DirUtils.make_tmp ("home-migrate-bin-XXXXXX");
            FileUtils.set_contents (bin + "/homectl", "#!/bin/sh\necho \"$@\"\n");
            FileUtils.chmod (bin + "/homectl", 0755);
            var old = Environment.get_variable ("PATH");
            Environment.set_variable ("PATH", bin + ":" + old, true);
            var result = new Migrate.Host ().run ({ "homectl", "activate", "ann" });
            Environment.set_variable ("PATH", old, true);
            assert_cmpstr (result.output, CompareOperator.EQ, "--no-ask-password activate ann\n");
        } catch (Error e) {
            error (e.message);
        }
    });
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/gate/unencrypted-or-moved-homes-are-left-alone", () => {
        var host = new Fake ();
        host.encrypted = false;
        assert_cmpstr (serve (host, "right"), CompareOperator.EQ, "skip");
        host = new Fake ();
        host.storage = "subvolume";
        assert_cmpstr (serve (host, "right"), CompareOperator.EQ, "skip");
    });
    Test.add_func ("/gate/on-battery-the-person-chooses", () => {
        var host = new Fake ();
        host.power = { false };
        assert_cmpstr (serve (host, "right", { "skip" }), CompareOperator.EQ, "ask battery|skip");
    });
    Test.add_func ("/gate/plugging-in-starts-it", () => {
        var host = new Fake ();
        host.power = { false, true };
        // It goes on to open the home, which the stand-in refuses
        assert_cmpstr (serve (host, "right", { "retry" }), CompareOperator.EQ, "ask battery|state preparing|skip");
    });
    Test.add_func ("/gate/a-wrong-password-is-asked-nothing", () => {
        var host = new Fake ();
        host.power = { false };
        assert_cmpstr (serve (host, "wrong"), CompareOperator.EQ, "skip");
    });
    Test.add_func ("/gate/discard-is-on-before-the-home-is-opened", () => {
        var host = new Fake ();
        serve (host, "right");
        var update = -1;
        var activate = -1;
        for (int i = 0; i < host.calls.length; i++) {
            if (host.calls[i] == "homectl update")
                update = i;
            if (host.calls[i] == "homectl activate")
                activate = i;
        }
        assert_cmpint (update, CompareOperator.GE, 0);
        assert_cmpint (activate, CompareOperator.GT, update);
    });
    add_switch_tests ();
    add_host_tests ();
    return Test.run ();
}
