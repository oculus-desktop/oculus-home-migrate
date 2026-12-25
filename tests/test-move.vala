// SPDX-License-Identifier: GPL-3.0-or-later
// Moving a home: what arrives, what is left, and carrying on after an interruption. Where a file's data is can only be
// asked of btrfs, and trimming takes privileges, so the mover's two calls for those are stood in for. Everything else
// is the real mover on real files in a temporary folder.

// The data of a file that starts with this is shared by all files that do
const string SHARED = "SHARED DATA";
const string[] KEEP = { ".identity", ".identity-blob" };
const int PIECE = 1 << 20;

[CCode (cname = "g_assert_cmpint", cheader_filename = "glib.h")]
extern void assert_cmpint64 (int64 n1, CompareOperator cmp, int64 n2);

class TestMover : Move.Mover {
    public TestMover (string source, string target, string journal, string[] keep) throws MoveError {
        base (source, target, journal, keep);
    }

    // The data as btrfs would list it, in pieces of a megabyte
    protected override Sys.Extent[] extents (int fd, uint64 inode, out int error) {
        error = 0;
        var head = new uint8[64];
        var got = Posix.pread (fd, head, 63, 0);
        var size = Posix.lseek (fd, 0, Posix.SEEK_END);
        var start = got > 0 ? (string) head : "";
        var shared = start.has_prefix (SHARED);
        uint64 address = shared ? 4096 : ((uint64) str_hash (start) + 2) << 20;
        Sys.Extent[] found = {};
        for (int64 offset = 0; offset < size; offset += PIECE) {
            var piece = Sys.Extent ();
            piece.offset = offset;
            piece.length = int64.min (PIECE, size - offset);
            piece.address = address;
            piece.inner = offset;
            found += piece;
        }
        return found;
    }

    protected override int trim_file_system (string path) {
        return 0;
    }
}

string self;
string program;

// Everything a case makes is in its own folder, inside the run's
string base_folder;
string scratch;

string temporary_in (string folder) {
    var made = DirUtils.mkdtemp (folder + "/XXXXXX");
    assert_nonnull (made);
    return made;
}

string temporary () {
    return temporary_in (scratch);
}

void put (string path, string text) {
    try {
        FileUtils.set_contents (path, text);
    } catch (FileError e) {
        error (e.message);
    }
}

string content (string path) {
    try {
        string text;
        FileUtils.get_contents (path, out text);
        return text;
    } catch (FileError e) {
        error (e.message);
    }
}

void shell (string command) {
    try {
        int status;
        Process.spawn_sync (null, { "sh", "-ec", command }, null, SpawnFlags.SEARCH_PATH, null, null, null,
                            out status);
        Process.check_wait_status (status);
    } catch (Error e) {
        error ("%s: %s", command, e.message);
    }
}

string output (string command) {
    try {
        string found;
        Process.spawn_sync (null, { "sh", "-ec", command }, null, SpawnFlags.SEARCH_PATH, null, out found, null, null);
        return found;
    } catch (SpawnError e) {
        error (e.message);
    }
}

// Everything that should arrive: names, types, modes, owners, link counts, link targets, times and contents
string describe (string root) {
    return output ("cd '%s'; find . -mindepth 1 ! -name '.identity*' \\( -type d -printf '%%p %%y %%m %%U %%T@\\n' ".printf (root)
                   + "-o -printf '%p %y %m %U %n %s %T@ %l\\n' \\) | sort; "
                   + "find . -type f ! -name '.identity*' | sort | xargs -r sha256sum");
}

void label (string path, string name, string value) {
    assert_cmpint (Sys.set_xattr (path, name, value.data), CompareOperator.EQ, 0);
}

string label_of (string path, string name) {
    int error;
    var data = Sys.get_xattr (path, name, out error);
    assert_cmpint (error, CompareOperator.EQ, 0);
    var text = new StringBuilder ();
    text.append_len ((string) data, data.length);
    return text.str;
}

// A home with a bit of everything. `large` adds a file too big to move in one piece
string make_home (bool large) {
    var home = temporary ();
    put (home + "/.identity", "who this is");
    put (home + "/notes", "a few words\n");
    put (home + "/empty", "");
    DirUtils.create (home + "/Documents", 0750);
    put (home + "/Documents/report", "a report\n");
    put (home + "/Documents/copy-1", SHARED + " and more of it\n");
    put (home + "/Documents/copy-2", SHARED + " and more of it\n");
    DirUtils.create (home + "/Documents/Old", 0700);
    put (home + "/Documents/Old/draft", "a draft\n");
    shell ("cd '%s'; ln notes Documents/same-notes; ln -s Documents/report latest; mkfifo pipe; ".printf (home)
           + "chmod 640 notes; chmod 755 Documents/report; "
           + "touch -h -d '2020-02-02 02:02:02.5' Documents/report latest Documents/Old");
    label (home + "/notes", "user.colour", "blue");
    label (home + "/Documents", "user.label", "work");
    if (large)
        shell ("cd '%s'; head -c 70000000 /dev/urandom > video".printf (home));
    return home;
}

// Runs a move in a process of its own, to be ended where asked, and returns how it ended
int move_apart (string source, string target, string journal, string? die, int die_after, out string errors) {
    var environment = Environ.get ();
    if (die != null)
        environment = Environ.set_variable ((owned) environment, "OCULUS_MOVE_DIE", die, true);
    environment = Environ.set_variable ((owned) environment, "OCULUS_MOVE_STATS", "1", true);
    try {
        int status;
        Process.spawn_sync (null, { self, "--child", source, target, journal, die_after.to_string () }, environment,
                            0, null, null, out errors, out status);
        return Process.if_exited (status) ? Process.exit_status (status) : -1;
    } catch (SpawnError e) {
        error (e.message);
    }
}

void assert_moved (string source, string target, string expected) {
    assert_cmpstr (describe (target), CompareOperator.EQ, expected);
    assert_cmpstr (label_of (target + "/notes", "user.colour"), CompareOperator.EQ, "blue");
    assert_cmpstr (label_of (target + "/Documents", "user.label"), CompareOperator.EQ, "work");
    // Only what homed needs to open the home stays behind, and is in both
    assert_cmpstr (output ("ls -A '%s'".printf (source)), CompareOperator.EQ, ".identity\n");
    assert_cmpstr (content (target + "/.identity"), CompareOperator.EQ, "who this is");
}

void test_everything_arrives (void* fixture) {
    var source = make_home (true);
    var target = temporary ();
    var expected = describe (source);
    int64 last = -1, whole = -1;
    try {
        var mover = new TestMover (source, target, temporary () + "/journal", KEEP);
        mover.batch_max = 16 * PIECE;
        mover.run ((done, total) => {
            assert_cmpint64 ((int64) done, CompareOperator.GE, last);
            assert_cmpint64 ((int64) done, CompareOperator.LE, (int64) total);
            last = done;
            whole = total;
        });
    } catch (MoveError e) {
        error (e.message);
    }
    assert_cmpint64 (whole, CompareOperator.GE, 70000000);
    assert_cmpint64 (last, CompareOperator.GE, 0);
    assert_moved (source, target, expected);
}

void test_interrupted_between_batches (void* fixture) {
    var source = make_home (true);
    var target = temporary ();
    var journal = temporary () + "/journal";
    var expected = describe (source);
    string errors;
    var runs = 0;
    // Each run stops after a few batches; together they finish the move. (A large file starts with a batch of its own,
    // so a run has to be allowed more than one to get anywhere)
    while (move_apart (source, target, journal, null, 3, out errors) == 9) {
        assert_cmpint (++runs, CompareOperator.LT, 20);
    }
    assert_cmpint (runs, CompareOperator.GT, 1);
    assert_moved (source, target, expected);
    // Where the time went is printed when asked
    assert_true ("finish" in errors);
}

void test_interrupted_anywhere (void* fixture) {
    foreach (unowned string point in new string[] {
        "directory-made:1", "source-lifted:2", "large-recorded:1", "large-lifted:1", "large-copied:2",
        "large-partial:1", "large-punched:2", "large-applied:1", "created:3", "data:1", "cloned:1", "applied:4",
        "unlocked:1", "linked:1", "finished:1", "synced:1", "committed:1", "releasing:2", "root:1"
    }) {
        var source = make_home (true);
        var target = temporary ();
        var journal = temporary () + "/journal";
        var expected = describe (source);
        string errors;
        var status = move_apart (source, target, journal, point, 0, out errors);
        if (status != 9 && status != 0)
            error ("%s: %d %s", point, status, errors);
        if (status == 9) {
            status = move_apart (source, target, journal, null, 0, out errors);
            if (status != 0)
                error ("after %s: %d %s", point, status, errors);
        }
        Test.message ("%s", point);
        assert_moved (source, target, expected);
        shell ("rm -rf '%s' '%s' '%s'".printf (source, target, Path.get_dirname (journal)));
    }
}

void test_what_cannot_be_moved (void* fixture) {
    var root = temporary ();
    try {
        new TestMover (root, root, root + "/no/such/journal", KEEP);
        assert_not_reached ();
    } catch (MoveError e) {
        assert_true ("journal" in e.message);
    }
    try {
        new TestMover (root + "/missing", root, root + "/journal", KEEP).run ();
        assert_not_reached ();
    } catch (MoveError e) {
        assert_true (root + "/missing" in e.message);
    }
    // The target must exist, and nothing leaves the source when it can't be written
    var source = make_home (false);
    var before = describe (source);
    try {
        new TestMover (source, root + "/not-there", root + "/journal-2", KEEP).run ();
        assert_not_reached ();
    } catch (MoveError e) {
        assert_true (e is MoveError.FAILED);
    }
    assert_cmpstr (describe (source), CompareOperator.EQ, before);
}

void test_program (void* fixture) {
    try {
        int status;
        string errors;
        Process.spawn_sync (null, { program, "--nonsense" }, null, 0, null, null, out errors, out status);
        assert_cmpint (Process.exit_status (status), CompareOperator.EQ, 1);
        assert_true ("usage:" in errors);
        var root = temporary ();
        Process.spawn_sync (null, { program, "--move", root + "/missing", root, root + "/journal", "16", "0" }, null, 0,
                            null, null, out errors, out status);
        assert_cmpint (Process.exit_status (status), CompareOperator.EQ, 1);
        assert_true (root + "/missing" in errors);
    } catch (SpawnError e) {
        error (e.message);
    }
}

// A computer on which everything is in order, with a home in the image and the account homed keeps
class Computer : Migrate.Host {
    public string[] calls = {};
    public string[] broken = {};
    public int64 short_of = 0;
    public bool full = false;
    bool registered = true;
    bool mounted = false;
    string storage = "luks";
    public Migrate.Paths paths;

    public Computer () {
        var root = temporary ();
        paths = new Migrate.Paths ("ann", root, root);
        paths.image = root + "/ann.home";
        paths.old_image = root + "/.ann.home.migrated";
        paths.staging = root + "/.ann.migrating";
        paths.home = root + "/ann.homedir";
        paths.raw = root + "/raw";
        put (paths.image, "the image");
        DirUtils.create_with_parents (paths.raw + "/ann", 0700);
        put (paths.raw + "/ann/.identity", "who this is");
        put (paths.raw + "/ann/letter", "dear you\n");
    }

    public override Migrate.Result run (string[] argv, string? password = null) throws MigrateError {
        var words = argv[0] + " " + argv[1];
        calls += words;
        var result = new Migrate.Result ();
        if (words in broken) {
            result.status = 1;
        } else if (argv[0] == "mountpoint") {
            result.status = mounted ? 0 : 1;
        } else if (argv[0] == "umount") {
            mounted = false;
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

    public override bool on_mains_power () {
        return true;
    }

    public override string home_filesystem () {
        return "btrfs";
    }

    public override bool system_disk_encrypted () {
        return true;
    }

    public override void move_files (Migrate.Paths paths, bool started, Migrate.Say say)
        throws MigrateError, MoveError {
        mounted = true;
        if (short_of > 0)
            throw new MigrateError.BLOCKED ("space %s".printf (short_of.to_string ()));
        if (full)
            throw new MoveError.NO_SPACE ("0 MiB free");
        DirUtils.create (paths.staging, 0700);
    }

    public override Move.Mover mover (string source, string target, string journal, string[] keep) throws MoveError {
        return new TestMover (source, target, journal, keep);
    }

    public string serve (string password) {
        string[] replies = {};
        Migrate.Say say = (line) => { replies += line.has_prefix ("progress ") ? "progress" : line; };
        new Migrate.Migration (this, paths, say).serve (password, () => "skip");
        return string.joinv ("|", replies);
    }
}

void test_migration (void* fixture) {
    var computer = new Computer ();
    var said = computer.serve ("right");
    assert_true (said.has_prefix ("state preparing|progress"));
    assert_true (said.has_suffix ("|state finishing|state finishing|ok"));
    assert_cmpstr (content (computer.paths.home + "/letter"), CompareOperator.EQ, "dear you\n");
    assert_false (FileUtils.test (computer.paths.image, FileTest.EXISTS));
    assert_false (FileUtils.test (computer.paths.old_image, FileTest.EXISTS));
    assert_false (FileUtils.test (computer.paths.state, FileTest.EXISTS));
    assert_false (FileUtils.test (computer.paths.journal, FileTest.EXISTS));
    assert_true ("umount " + computer.paths.raw in computer.calls);
    assert_true ("homectl adopt" in computer.calls);
}

void test_migration_stops (void* fixture) {
    var computer = new Computer ();
    computer.short_of = 1000;
    assert_cmpstr (computer.serve ("right"), CompareOperator.EQ, "state preparing|ask space 1000|skip");
    // What was opened for the attempt is closed again
    assert_true ("umount " + computer.paths.raw in computer.calls);
    assert_false (FileUtils.test (computer.paths.state, FileTest.EXISTS));

    computer = new Computer ();
    computer.full = true;
    assert_cmpstr (computer.serve ("right"), CompareOperator.EQ,
                   "state preparing|stopped Not enough free disk space to continue.");
    assert_true ("umount " + computer.paths.raw in computer.calls);

    computer = new Computer ();
    computer.broken = { "homectl activate" };
    assert_cmpstr (computer.serve ("right"), CompareOperator.EQ, "state preparing|skip");
    assert_false (FileUtils.test (computer.paths.staging, FileTest.EXISTS));

    // A half moved home is not signed into, and the person is told
    computer = new Computer ();
    put (computer.paths.state, "{\"phase\": \"moving\"}");
    assert_cmpstr (computer.serve ("wrong"), CompareOperator.EQ,
                   "state resuming|fail The password is incorrect or the home could not be opened");
    assert_true (FileUtils.test (computer.paths.raw + "/ann/letter", FileTest.EXISTS));
}

void set_up (void* fixture) {
    scratch = temporary_in (base_folder);
}

void tear_down (void* fixture) {
    shell ("rm -rf '%s'".printf (scratch));
}

void add_cases () {
    var move_suite = new TestSuite ("move");
    move_suite.add (new TestCase ("everything-arrives", set_up, test_everything_arrives, tear_down));
    move_suite.add (new TestCase ("interrupted-between-batches", set_up, test_interrupted_between_batches, tear_down));
    move_suite.add (new TestCase ("interrupted-anywhere", set_up, test_interrupted_anywhere, tear_down));
    move_suite.add (new TestCase ("what-cannot-be-moved", set_up, test_what_cannot_be_moved, tear_down));
    TestSuite.get_root ().add_suite ((owned) move_suite);
    var program_suite = new TestSuite ("program");
    program_suite.add (new TestCase ("refuses-what-it-does-not-understand", set_up, test_program, tear_down));
    TestSuite.get_root ().add_suite ((owned) program_suite);
    var migration_suite = new TestSuite ("migration");
    migration_suite.add (new TestCase ("from-image-to-subvolume", set_up, test_migration, tear_down));
    migration_suite.add (new TestCase ("stops-without-losing-anything", set_up, test_migration_stops, tear_down));
    TestSuite.get_root ().add_suite ((owned) migration_suite);
}

int main (string[] args) {
    if (args.length == 6 && args[1] == "--child") {
        try {
            var mover = new TestMover (args[2], args[3], args[4], KEEP);
            mover.batch_max = 16 * PIECE;
            mover.die_after = int.parse (args[5]);
            mover.run ();
            return 0;
        } catch (MoveError e) {
            printerr ("%s\n", e.message);
            return 1;
        }
    }
    Test.init (ref args);
    self = args[0];
    program = args[1];
    try {
        base_folder = DirUtils.make_tmp ("home-move-XXXXXX");
    } catch (FileError e) {
        error (e.message);
    }
    // A move gives each file the labels it had. Some build roots refuse that for their own files (an SELinux labelled
    // overlay does): nothing can be moved there, whatever the mover does
    var probe = base_folder + "/probe";
    put (probe, "");
    int error;
    foreach (unowned string name in Sys.list_xattrs (probe, out error)) {
        if (Sys.set_xattr (probe, name, Sys.get_xattr (probe, name, out error)) != 0) {
            print ("1..0 # SKIP %s can't be set here\n", name);
            shell ("rm -rf '%s'".printf (base_folder));
            return 77;
        }
    }
    add_cases ();
    var status = Test.run ();
    shell ("rm -rf '%s'".printf (base_folder));
    return status;
}
