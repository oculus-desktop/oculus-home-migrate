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

/* A folder of its own for each case, removed afterwards whether or not the case made anything in it */
string scratch;

void set_up (void* fixture) {
    try {
        scratch = DirUtils.make_tmp ("home-migrate-XXXXXX");
    } catch (FileError e) {
        error (e.message);
    }
}

void tear_down (void* fixture) {
    try {
        new Subprocess (SubprocessFlags.NONE, "rm", "-rf", scratch).wait_check ();
    } catch (Error e) {
        error (e.message);
    }
}

// Every path the migration renames or deletes, inside a temporary folder
Migrate.Paths in_temporary (string? phase) {
    try {
        var root = scratch;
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

void case_switch_moves_the_new_home_into_place_and_adopts_it (void* fixture) {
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
}

void case_switch_a_failed_unregister_keeps_the_phase (void* fixture) {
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
}

void case_verify_the_old_image_goes_only_after_the_home_opened (void* fixture) {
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
}

void case_verify_a_wrong_password_deletes_nothing (void* fixture) {
    var paths = in_temporary ("verify");
    touch (paths.old_image);
    var host = new Homed ();
    assert_cmpstr (serve_at (host, paths, "wrong"), CompareOperator.EQ, "state finishing|skip");
    assert_true (FileUtils.test (paths.old_image, FileTest.EXISTS));
    assert_cmpint (host.calls.length, CompareOperator.EQ, 1);  // only the deactivate
}

void case_state_unreadable_state_is_not_signed_into (void* fixture) {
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
}

void add_cases () {
    var switch_suite = new TestSuite ("switch");
    switch_suite.add (new TestCase ("moves-the-new-home-into-place-and-adopts-it", set_up, case_switch_moves_the_new_home_into_place_and_adopts_it, tear_down));
    switch_suite.add (new TestCase ("a-failed-unregister-keeps-the-phase", set_up, case_switch_a_failed_unregister_keeps_the_phase, tear_down));
    TestSuite.get_root ().add_suite ((owned) switch_suite);
    var verify_suite = new TestSuite ("verify");
    verify_suite.add (new TestCase ("the-old-image-goes-only-after-the-home-opened", set_up, case_verify_the_old_image_goes_only_after_the_home_opened, tear_down));
    verify_suite.add (new TestCase ("a-wrong-password-deletes-nothing", set_up, case_verify_a_wrong_password_deletes_nothing, tear_down));
    TestSuite.get_root ().add_suite ((owned) verify_suite);
    var state_suite = new TestSuite ("state");
    state_suite.add (new TestCase ("unreadable-state-is-not-signed-into", set_up, case_state_unreadable_state_is_not_signed_into, tear_down));
    TestSuite.get_root ().add_suite ((owned) state_suite);
}

// A homectl that says what it was asked, ahead of the real one on PATH
string old_path;

void set_up_homectl (void* fixture) {
    set_up (fixture);
    try {
        FileUtils.set_contents (scratch + "/homectl", "#!/bin/sh\necho \"$@\"\n");
    } catch (FileError e) {
        error (e.message);
    }
    FileUtils.chmod (scratch + "/homectl", 0755);
    old_path = Environment.get_variable ("PATH");
    Environment.set_variable ("PATH", scratch + ":" + old_path, true);
}

void tear_down_homectl (void* fixture) {
    Environment.set_variable ("PATH", old_path, true);
    tear_down (fixture);
}

void case_homectl_never_prompts (void* fixture) {
    try {
        var result = new Migrate.Host ().run ({ "homectl", "activate", "ann" });
        assert_cmpstr (result.output, CompareOperator.EQ, "--no-ask-password activate ann\n");
    } catch (MigrateError e) {
        error (e.message);
    }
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
    var homectl_suite = new TestSuite ("host");
    homectl_suite.add (new TestCase ("homectl-never-prompts", set_up_homectl, case_homectl_never_prompts,
                                     tear_down_homectl));
    TestSuite.get_root ().add_suite ((owned) homectl_suite);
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
    add_cases ();
    add_host_tests ();
    return Test.run ();
}
