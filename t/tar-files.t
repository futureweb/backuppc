#!/usr/bin/perl

# With $Conf{BackupFilesOnly}, a tar archive can contain files without the entries for their directories, and the
# files of a directory don't have to be in a row.

use strict;
use warnings;

use Cwd;
use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );
require BackupPC::XS;
my $tar = TestBackupPC::which("tar");
plan(skip_all => "GNU tar is required") if ( !$tar || `$tar --version` !~ /GNU tar/ );

my $t;

sub config
{
    my(@files) = @_;
    my $only = @files ? "\$Conf{BackupFilesOnly} = {'*' => [" . join(", ", map {"'/$_'"} @files) . "]};" : "";
    $t->config(<<"EOF");
\$Conf{XferMethod}      = 'tar';
\$Conf{TarShareName}    = ['$t->{dir}/client'];
\$Conf{TarClientPath}   = '$tar';
\$Conf{TarClientCmd}    = '\$tarPath -c -v -f - -C \$shareName+ --sort=name --totals';
\$Conf{TarFullArgs}     = '\$fileList+';
\$Conf{TarIncrArgs}     = '--newer=\$incrDate+ \$fileList+';
$only
EOF
}

#
# Make a backup, which should contain these files and directories, and check all backups
#
sub backup
{
    my($name, $type, @expected) = @_;
    my $num = $t->dump($type);
    if ( !defined($num) ) {
        fail($name);
        diag($t->{output});
        return;
    }
    my $all = $t->{expected}{$num};
    $t->{expected}{$num} = {map { ($_ => $all->{$_}) } @expected};
    $t->backupsOk($name);
}

sub change
{
    my($name) = @_;
    $t->client($name => "changed $name " . rand() . "\n");
    utime(undef, undef, "$t->{dir}/client/$name");
}

subtest(
    "only some files" => sub {
        $t = TestBackupPC->new();
        $t->client(map { ($_ => "$_\n") } qw(top etc/passwd etc/hosts etc/other etc/a/b/c etc/a/d var/x var/y/z));
        my @files = qw(etc/passwd var/x etc/hosts top etc/a/b/c etc/a/d);
        my @all   = (@files, qw(etc etc/a etc/a/b var));
        config(@files);
        backup("first full backup",  "-f", @all);
        backup("second full backup", "-f", @all);
        change("etc/hosts");
        backup("incremental backup", "-i", @all);
        change("etc/a/d");
        backup("full backup", "-f", @all);
        config(grep { $_ ne "etc/passwd" && $_ !~ m{^var} } @files);
        backup("files are removed from the list", "-f", grep { $_ ne "etc/passwd" && $_ !~ m{^var} } @all);
        config(@files, "var");
        backup("files are added to the list", "-f", @all, qw(var/y var/y/z));
        config();
        backup("all files", "-f", @all, qw(etc/other var/y var/y/z));
        backup("all files", "-f", @all, qw(etc/other var/y var/y/z));
    }
);

subtest(
    "empty files" => sub {
        $t = TestBackupPC->new();
        $t->client("dir/file" => "1\n", "tree/sub/file" => "2\n", "empty" => "", "filled" => "3\n", "link" => "4\n");
        config();
        is($t->dump("-f"), 0, "full backup");
        is($t->dump("-i"), 1, "incremental backup");
        system("rm", "-r", "$t->{dir}/client/tree");
        $t->client("dir/new" => "", "tree" => "", "filled" => "", "empty" => "now with contents\n");
        utime(undef, undef, map {"$t->{dir}/client/$_"} qw(dir/new tree filled empty));
        is($t->dump("-i"), 2, "new empty files");
        is($t->dump("-f"), 3, "full backup");
        $t->backupsOk("all backups");
    }
);

#
# The remaining tests use archives that are made here: a list of [type, name, contents or link]
#
sub archive
{
    my $str = "";
    foreach my $m ( @_ ) {
        my($type, $name, $data) = @$m;
        $data = "" if ( !defined($data) );
        if ( length($name) > 99 ) {
            $str .= member("L", "././\@LongLink", "$name\0");
        }
        $str .= $type =~ /[12]/ ? member($type, $name, "", $data) : member($type, $name, $data);
    }
    return $str . "\0" x 1024;
}

sub member
{
    my($type, $name, $data, $link, $prefix) = @_;
    my $head = pack(
        "a100a8a8a8a12a12A8a1a100a6a2a32a32a8a8a155x12",
        $name,                           $type eq "5" ? "0000755" : "0000644",
        "0000000",                       "0000000",
        sprintf("%011o", length($data)), "14000000000",
        "",                              $type,
        defined($link) ? $link : "",     "ustar",
        "00",                            "",
        "",                              "0000000",
        "0000000",                       defined($prefix) ? $prefix : ""
    );
    substr($head, 148, 8) = sprintf("%06o\0 ", unpack("%16C*", $head));
    return $head . $data . "\0" x (-length($data) % 512);
}

#
# Make a backup of an archive, which should contain these files: path => contents.  Returns the number.
#
sub backupArchive
{
    my($type, $archive, %expected) = @_;
    $archive = archive(@$archive) if ( ref($archive) );
    $t->write("$t->{dir}/archive", $archive);
    $t->run("BackupPC_dump", "-m", $type, "h1");
    if ( $t->{output} !~ /backup complete/ ) {
        fail("backup");
        diag($t->{output});
        return;
    }
    my($num) = reverse($t->nums());
    $t->{expected}{$num} = \%expected;
    return $num;
}

sub newArchiveHost
{
    $t = TestBackupPC->new();
    $t->write("$t->{dir}/install/archiveclient",
        "#!/bin/sh\necho ./file >&2\ncat $t->{dir}/archive\necho Total bytes written: 10240 >&2\n", 0755);
    $t->config(<<"EOF");
\$Conf{XferMethod}   = 'tar';
\$Conf{TarShareName} = ['$t->{dir}/client'];
\$Conf{TarClientCmd} = '$t->{dir}/install/archiveclient';
EOF
}

#
# All backups are right, the references are right, and nothing gets lost when the pool is cleaned
#
sub allOk
{
    my $before = refCounts();
    $t->run("BackupPC_refCountUpdate", "-h", "h1", "-o", "3");
    cmp_ok(scalar(keys(%$before)), ">", 2, "there are reference counts");
    is_deeply($before, refCounts(), "they are right");
    $t->nightly(3);
    $t->backupsOk("all backups");
}

sub refCounts
{
    my %cnt;
    foreach my $file ( glob("$t->{dir}/data/pc/h1/refCnt/poolCnt.*") ) {
        my $refs = BackupPC::XS::PoolRefCnt::new();
        $refs->read($file);
        my $idx = 0;
        while ( 1 ) {
            my($digest, $count);
            ($digest, $count, $idx) = $refs->iterate($idx);
            last if ( !defined($digest) );
            $cnt{unpack("H*", $digest)} = $count if ( $count );
        }
    }
    return \%cnt;
}

my $D   = "(directory)";
my @dir = (["5", "./"], ["5", "./d/"]);

foreach my $last ( "-i", "-f" ) {
    subtest(
        "directory with hardlinks is replaced or removed, $last" => sub {
            foreach my $case ( "removed", "file", "empty file" ) {
                next if ( $case eq "removed" && $last eq "-i" );
                newArchiveHost();
                my $links  = [@dir, ["0", "./d/a", "links\n"], ["1", "./d/b", "./d/a"], ["5", "./d/sub/"], ["1", "./d/sub/c", "./d/a"], ["0", "./top", "top\n"]];
                my %links  = (d => $D, "d/a" => "links\n", "d/b" => "links\n", "d/sub" => $D, "d/sub/c" => "links\n", top => "top\n");
                my $change = $case eq "file" ? "changed\n" : "";
                is(backupArchive("-f", $links, %links), 0, "$case: full");
                is(backupArchive("-i", [["5", "./"]], %links), 1, "incremental");
                is(
                    backupArchive(
                        $last,
                        $case eq "removed"
                        ? [["5", "./"], ["0", "./top", "top\n"]]
                        : [["5", "./"], ["0", "./d", $change], ["0", "./top", "top\n"]],
                        top => "top\n",
                        $case eq "removed" ? () : (d => $change)
                    ),
                    2,
                    "$case"
                );
                allOk();
            }
        }
    );
}

subtest(
    "killed while a directory with hardlinks is removed" => sub {
        plan(skip_all => "a newer BackupPC::XS is required") if ( !BackupPC::XS::AttribCache->can("keepDeleted") );
        newArchiveHost();
        my @files = map { (["0", "./d/a$_", "links $_\n"], ["1", "./d/b$_", "./d/a$_"]) } 1 .. 5;
        my %files = (d => $D, top => "top\n", map { ("d/a$_" => "links $_\n", "d/b$_" => "links $_\n") } 1 .. 5);
        backupArchive("-f", [@dir, @files, ["0", "./top", "top\n"]], %files);
        backupArchive("-i", [["5", "./"]], %files);
        $t->save();
        my $prog = "$t->{dir}/install/bin/BackupPC_tarExtract";
        rename($prog, "$prog.orig");
        my($killed, @wrong);
        for ( my $step = 1 ; $step == 1 || $killed ; $step++ ) {
            $t->reset();
            my $cmd = join(" ", $t->stepsCommand("kill", $step, "$prog.orig"));
            $t->write($prog, "#!/bin/sh\n$cmd \"\$\@\"\nstatus=\$?\necho \$status > $t->{dir}/status\nexit \$status\n", 0755);
            $t->write("$t->{dir}/archive", archive(["5", "./"], ["0", "./top", "top\n"]));
            $t->run("BackupPC_dump", "-m", "-f", "h1");
            $killed = $t->read("$t->{dir}/status") == 137;
            push(@wrong, map {"step $step: $_"} $t->wrong(0, 1));
            last if ( @wrong > 5 );
        }
        rename("$prog.orig", $prog);
        is(join("\n", @wrong), "", "the older backups are right");
    }
);

foreach my $case ( "removed", "replaced", "changed and replaced", "only one replaced", "missing" ) {
    subtest(
        "the inode of a hardlink can't be read, $case" => sub {
            plan(skip_all => "root can read each file") if ( $> == 0 );
            newArchiveHost();
            my $top = ["0", "./top", "top\n"];
            backupArchive("-f", [@dir, ["0", "./d/a", "links\n"], ["1", "./d/b", "./d/a"], ["0", "./d/x", "x\n"], $top],
                d => $D, "d/a" => "links\n", "d/b" => "links\n", "d/x" => "x\n", top => "top\n");
            backupArchive("-i", [["5", "./"]], %{$t->{expected}{0}});
            my($inodes) = glob("$t->{dir}/data/pc/h1/1/inode/*");
            $case eq "missing" ? unlink(glob("$inodes/attrib*")) : chmod(0300, $inodes);
            my $type    = $case =~ /replaced/ ? "-i" : "-f";
            my @archive = (
                ["5", "./"],
                $case eq "changed and replaced" ? ["0", "./d/x", "changed\n"] : (),
                $case eq "only one replaced" ? ["0", "./d/a", "file\n"] : $case =~ /replaced/ ? ["0", "./d", "file\n"] : (),
                $top
            );
            $t->write("$t->{dir}/archive", archive(@archive));
            $t->run("BackupPC_dump", "-m", $type, "h1");
            if ( $case eq "missing" ) {
                like($t->{output}, qr/backup complete/, "a lost inode doesn't stop the backups");
                return;
            }
            unlike($t->{output}, qr/backup complete/, "the backup fails");
            chmod(0700, glob("$t->{dir}/data/pc/h1/*/inode/*"));
            $t->backupsOk("the older backups are right", 0, 1);
            my %next =
                $case eq "only one replaced" ? (%{$t->{expected}{1}}, "d/a" => "file\n")
              : $case =~ /replaced/          ? (d => "file\n", top => "top\n")
              :                                (top => "top\n");
            backupArchive($type, \@archive, %next);
            my($num) = reverse($t->nums());
            $t->backupsOk("the next backup", 0, 1, $num);
        }
    );
}

subtest(
    "some of the links are outside of the directory" => sub {
        newArchiveHost();
        my $links = [@dir, ["0", "./d/a", "links\n"], ["1", "./d/b", "./d/a"], ["1", "./x", "./d/a"]];
        my %links = (d => $D, "d/a" => "links\n", "d/b" => "links\n", x => "links\n");
        backupArchive("-f", $links, %links);
        backupArchive("-i", [["5", "./"]], %links);
        backupArchive("-f", [["5", "./"], ["0", "./x", "links\n"]], x => "links\n");
        backupArchive("-f", [["5", "./"], ["0", "./y", "y\n"]], y => "y\n");
        allOk();
    }
);

subtest(
    "more directories than the cache has, without an entry for the share" => sub {
        newArchiveHost();
        my %files = map { ("many/$_" => $D, "many/$_/f" => "$_\n") } 1 .. 500;
        my @files = map { ["0", "many/$_/f", "$_\n"] } 1 .. 500;
        backupArchive("-f", \@files, many => $D, %files);
        backupArchive("-i", [["5", "./"]], many => $D, %files);
        backupArchive("-f", [["0", "many/7/f", "7\n"]], many => $D, "many/7" => $D, "many/7/f" => "7\n");
        allOk();
    }
);

subtest(
    "an incremental backup changes a file and then replaces its directory" => sub {
        newArchiveHost();
        my %files = (d => $D, "d/s" => $D, "d/s/x" => "x\n", "d/s/y" => "y\n", map { ("d/$_" => $D) } 1 .. 120);
        backupArchive("-f", [@dir, ["5", "./d/s/"], ["0", "./d/s/x", "x\n"], ["0", "./d/s/y", "y\n"], map { ["5", "./d/$_/"] } 1 .. 120], %files);
        backupArchive("-i", [["5", "./"]], %files);
        backupArchive("-i", [["5", "./"], ["0", "d/s/x", "changed\n"], ["0", "d", "file\n"]], d => "file\n");
        allOk();
    }
);

subtest(
    "links are removed in one directory and changed in another one" => sub {
        newArchiveHost();
        backupArchive("-f", [["5", "./"], ["5", "./a/"], ["0", "./a/y", "l\n"], ["5", "./b/"], ["1", "./b/z", "./a/y"]],
            a => $D, "a/y" => "l\n", b => $D, "b/z" => "l\n");
        backupArchive("-i", [["5", "./"]], a => $D, "a/y" => "l\n", b => $D, "b/z" => "l\n");
        backupArchive("-f", [["0", "a/x", "x\n"], ["0", "b/z", "changed\n"]], a => $D, "a/x" => "x\n", b => $D, "b/z" => "changed\n");
        allOk();
    }
);

subtest(
    "new hardlinks" => sub {
        newArchiveHost();
        backupArchive("-f", [["5", "./"], ["0", "./old", "old\n"]], old => "old\n");
        backupArchive("-i", [["5", "./"]], old => "old\n");
        my @new = (["0", "./x", "new\n"], ["1", "./y", "./x"], ["1", "./z", "./x"], ["1", "./old2", "./old"]);
        my %new = (old => "old\n", old2 => "old\n", x => "new\n", y => "new\n", z => "new\n");
        backupArchive("-i", [["5", "./"], @new], %new);
        backupArchive("-i", [["5", "./"], ["0", "./y", "y\n"]], %new, y => "y\n");
        allOk();
    }
);

subtest(
    "the same file twice" => sub {
        newArchiveHost();
        backupArchive("-f", [["5", "./"], ["0", "./x", "x\n"], ["1", "./x", "./x"]], x => "x\n");
        backupArchive("-i", [["5", "./"], ["0", "./x", "xx\n"], ["1", "./x", "./x"], ["0", "././x", "xx\n"]], x => "xx\n");
        backupArchive("-i", [["5", "./"], ["0", "./x", "xxx\n"], ["0", "./x", "xxxx\n"]], x => "xxxx\n");
        allOk();
    }
);

subtest(
    "file and directory with the same name" => sub {
        newArchiveHost();
        backupArchive("-f", [@dir, ["0", "./d/old", "old\n"]], d => $D, "d/old" => "old\n");
        backupArchive("-i", [["5", "./"]], d => $D, "d/old" => "old\n");
        backupArchive("-i", [["5", "./"], ["0", "d/x", "x\n"], ["0", "d", "file\n"], ["0", "d/y", "y\n"]], d => $D, "d/y" => "y\n");
        backupArchive("-i", [["5", "./"], ["0", "d", ""]], d => "");
        backupArchive("-i", [["5", "./"], ["0", "d/z", "z\n"]], d => $D, "d/z" => "z\n");
        allOk();
    }
);

subtest(
    "names" => sub {
        newArchiveHost();
        my $long = "long" x 40;
        my %long = ("$long-1" => "1\n", "$long-2" => "1\n");
        backupArchive(
            "-f",
            [["5", "./"], ["0", "././README", "1\n"], ["0", "/./abs//file", "2\n"], ["5", "./0/"], ["0", "./0/0", "3\n"], ["5", "./e/"], ["0", "./e/l\n", "4\n"], ["0", "./e/l", "5\n"]],
            README => "1\n", abs => $D, "abs/file" => "2\n", 0 => $D, "0/0" => "3\n", e => $D, "e/l\n" => "4\n", "e/l" => "5\n"
        );
        backupArchive("-f", [["0", "././README", "1\n"]], README => "1\n");
        backupArchive("-f", member("0", "file", "6\n", undef, "0") . archive(["0", "./README", "1\n"]), 0 => $D, "0/file" => "6\n", README => "1\n");
        backupArchive(
            "-f",
            member("L", "././\@LongLink", "$long-1\0") . member("0", substr($long, 0, 100), "1\n")
              . member("K", "././\@LongLink", "$long-1\0") . member("L", "././\@LongLink", "$long-2\0")
              . member("1", substr($long, 0, 100), "", substr($long, 0, 100)) . archive(),
            %long
        );
        allOk();
    }
);

subtest(
    "a directory is removed in the middle of the archive, and created again later" => sub {
        newArchiveHost();
        my @old = (["5", "./"], ["5", "./d/"], ["0", "./d/x", "x\n"], ["5", "./d/p/"], ["5", "./d/p/q/"], ["0", "./d/p/q/old", "old\n"], ["5", "./e/"], ["0", "./e/z", "z\n"]);
        my %old = (d => $D, "d/x" => "x\n", "d/p" => $D, "d/p/q" => $D, "d/p/q/old" => "old\n", e => $D, "e/z" => "z\n");
        backupArchive("-f", \@old, %old);
        backupArchive("-i", [["5", "./"]], %old);
        backupArchive("-f", [["0", "d/x", "x\n"], ["0", "e/z", "z\n"], ["0", "d/p/q/new", "new\n"]],
            d => $D, "d/x" => "x\n", "d/p" => $D, "d/p/q" => $D, "d/p/q/new" => "new\n", e => $D, "e/z" => "z\n");
        backupArchive("-i", [["5", "./"]], %{$t->{expected}{2}});
        backupArchive("-f", [["0", "d/x", "x\n"], ["0", "e/z", "z\n"], ["0", "d/p/q/new", "new\n"]], %{$t->{expected}{2}});
        allOk();
    }
);

#
# A share that is added later doesn't appear in the previous backup
#
subtest(
    "new share" => sub {
        foreach my $archive ( [["0", "d/x", "x\n"]], [["5", "./"], ["5", "./d/"], ["0", "./d/x", "x\n"]] ) {
            newArchiveHost();
            backupArchive("-f", [["5", "./"], ["0", "./x", "x\n"]], x => "x\n");
            backupArchive("-i", [["5", "./"]], x => "x\n");
            open(my $fh, ">>", "$t->{dir}/conf/config.pl") or die("Can't write config.pl: $!\n");
            print($fh "\$Conf{TarShareName} = ['$t->{dir}/client', '/new'];\n1;\n");
            close($fh);
            backupArchive("-i", $archive, d => $D, "d/x" => "x\n", x => "x\n");
            my $out = $t->run("BackupPC_ls", "-h", "h1", "-n", 1, "-s", "/new", "/");
            unlike($out, qr{^d.*/$}m, "not in the previous backup");
            $out = $t->run("BackupPC_attribPrint", "$t->{dir}/data/pc/h1/1/attrib");
            like($out, qr{'/new' => \{[^\}]*"type" => 10,}, "it's marked as created later");
            $out = $t->run("BackupPC_ls", "-h", "h1", "-n", 2, "-s", "/new", "/");
            like($out, qr{d/$}m, "in the new backup");
            $t->backupsOk("other share");
        }
    }
);

#
# Older versions didn't store the directories.  The files in the previous backups must not get lost.
#
subtest(
    "backup of an older version, and then a file instead of the directory" => sub {
        newArchiveHost();
        my $prog = "$t->{dir}/install/bin/BackupPC_tarExtract";
        my $new  = $t->read($prog);
        (my $old = $new) =~ s/^    parentDirs\(\$f\);\n//m or die("Can't change BackupPC_tarExtract\n");
        $t->write($prog, $old, 0755);
        backupArchive("-f", [["0", "d/old", "old\n"]]);
        backupArchive("-i", [["5", "./"]], d => $D, "d/old" => "old\n");
        $t->write($prog, $new, 0755);
        backupArchive("-i", [["5", "./"], ["0", "d", "file\n"]], d => "file\n");
        backupArchive("-i", [["5", "./"], ["5", "d/"], ["0", "d/new", "new\n"]], d => $D, "d/new" => "new\n");
        $t->backupsOk("all files", 1, 2, 3);
    }
);

foreach my $files ( ["etc/passwd", "etc/a/b/c"], [] ) {
    subtest(
        "backup of an older version, and then " . (@$files ? "the same files" : "all files") => sub {
            $t = TestBackupPC->new();
            $t->client(map { ($_ => "$_\n") } qw(etc/passwd etc/a/b/c));
            my $prog = "$t->{dir}/install/bin/BackupPC_tarExtract";
            my $new  = $t->read($prog);
            (my $old = $new) =~ s/^    parentDirs\(\$f\);\n//m or die("Can't change BackupPC_tarExtract\n");
            $t->write($prog, $old, 0755);
            config("etc/passwd", "etc/a/b/c");
            is($t->dump("-f"), 0, "full backup");
            is($t->dump("-i"), 1, "incremental backup");
            $t->write($prog, $new, 0755);
            config(@$files);
            change("etc/passwd");
            is($t->dump("-i"), 2, "incremental backup with the new version");
            $t->backupsOk("all files", 1, 2);
        }
    );
}

subtest(
    "backup of an older version, and then the files of a directory aren't in a row" => sub {
        my @files = qw(etc/passwd var/x etc/a/b/c);
        $t = TestBackupPC->new();
        $t->client(map { ($_ => "$_\n") } @files);
        my $prog = "$t->{dir}/install/bin/BackupPC_tarExtract";
        my $new  = $t->read($prog);
        (my $old = $new) =~ s/^    parentDirs\(\$f\);\n//m or die("Can't change BackupPC_tarExtract\n");
        $t->write($prog, $old, 0755);
        config(@files);
        is($t->dump("-f"), 0, "full backup");
        is($t->dump("-i"), 1, "incremental backup");
        $t->write($prog, $new, 0755);
        is($t->dump("-f"), 2, "full backup with the new version");
        $t->backupsOk("all files", 1, 2);
    }
);

SKIP: {
    skip("root can read each file", 1) if ( $> == 0 );
    subtest(
        "a directory with hardlinks can't be read for a moment" => sub {
            newArchiveHost();
            my $links = [@dir, ["0", "./d/a", "links\n"], ["1", "./d/b", "./d/a"], ["0", "./top", "top\n"]];
            my %links = (d => $D, "d/a" => "links\n", "d/b" => "links\n", top => "top\n");
            backupArchive("-f", $links, %links);
            backupArchive("-i", [["5", "./"]], %links);
            my($dir) = glob("$t->{dir}/data/pc/h1/1/f*/fd");
            chmod(0, $dir);
            $t->write("$t->{dir}/archive", archive(["5", "./"], ["0", "./top", "top\n"]));
            $t->run("BackupPC_dump", "-m", "-f", "h1");
            unlike($t->{output}, qr/backup complete/, "backup fails");
            chmod(0750, $_) foreach ( glob("$t->{dir}/data/pc/h1/[0-9]*/f*/fd") );
            backupArchive("-f", [["5", "./"], ["0", "./top", "top\n"]], top => "top\n");
            $t->backupsOk("no backup lost the contents of the links", 0, 1, ($t->nums())[-1]);
        }
    );
}

subtest(
    "directories whose names are too long" => sub {
        $t = TestBackupPC->new();
        $t->client("dir/file" => "1\n");
        config();
        is($t->dump("-f"), 0, "backup");
        my $name = "x" x 255;
        $t->client("$name/file" => "2\n");
        change("dir/new");
        #
        # a deep directory, for which there isn't enough space for the attrib file
        #
        my $path = "$t->{dir}/client";
        my $max  = 4095 - 30 - length("$t->{dir}/data/pc/h1/1/f" . "%2f" x ($path =~ tr{/}{}) . $path);
        my $cwd  = Cwd::getcwd();
        chdir($path);
        for ( my $len = 0 ; $len < $max ; $len += 102 ) {
            my $part = "y" x ($max - $len > 102 ? 100 : $max - $len);
            mkdir($part) && chdir($part) or die("can't create $part: $!\n");
        }
        open(my $fh, ">", "file");
        close($fh);
        chdir($cwd);
        foreach my $type ( "-i", "-f" ) {
            my $num = $t->dump($type);
            ok(defined($num), "next backup is complete, $type") or diag($t->{output});
            like($t->restore($num)->{"dir/new"}, qr/^changed/, "it has the other files");
        }
        system("rm", "-rf", "$path/" . "y" x 100, "$path/$name");
        $t->backupsOk("the next one", $t->dump("-f"));
    }
);

SKIP: {
    skip("root can read each file", 1) if ( $> == 0 );
    subtest(
        "the last backup can't be copied completely" => sub {
            $t = TestBackupPC->new();
            $t->client(map { ("dir$_/file" => "$_\n") } 1 .. 9);
            config();
            is($t->dump("-f"), 0, "full backup");
            my($dir) = glob("$t->{dir}/data/pc/h1/0/f*/fdir7");
            chmod(0, $dir);
            change("a");
            change("new");
            #
            # the transfer fails too; the partial backup must not be the base of an incremental one
            #
            my $conf = "$t->{dir}/conf/config.pl";
            $t->write("$t->{dir}/install/cut", "#!/bin/sh\n$tar \"\$@\" | head -c 3000\n", 0755);
            $t->write($conf, $t->read($conf) . "\$Conf{TarClientPath} = '$t->{dir}/install/cut';\n");
            is($t->dump("-i"), undef, "backup fails") or diag($t->{output});
            like($t->read("$t->{dir}/data/pc/h1/backups"), qr/^1\tpartial\t/m, "there is a partial one");
            config();
            my $num = $t->dump("-i");
            $t->backupsOk("the next one has all the files", $num);
            $num = $t->dump("-f");
            change("new");
            $num = $t->dump("-i");
            like($t->read("$t->{dir}/data/pc/h1/backups"), qr/^$num\tincr\t/m, "and then there is an incremental one");
            $t->backupsOk("with all the files", $num);
            chmod(0750, $dir);
        }
    );
}

done_testing();
