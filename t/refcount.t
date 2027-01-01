#!/usr/bin/perl

# Pool files must not be removed if the reference counts are incomplete.

use strict;
use warnings;

use FindBin;
use Socket;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );

#
# Three backups with different versions of the files
#
sub setup
{
    my $t = TestBackupPC->new();
    $t->client(map { ("dir$_/file", "first $_\n") } 1 .. 40);
    $t->dump("-f");
    $t->client(map { ("dir$_/file", "second version $_\n") } 11 .. 20);
    $t->dump("-i");
    $t->client(map { ("dir$_/file", "the third version $_\n") } 16 .. 25);
    $t->dump("-i");
    $t->nightly();
    return $t;
}

my @Damage = (
    ["empty"   => sub { my($t, $file) = @_; $t->write($file, ""); }],
    ["damaged" => sub { my($t, $file) = @_; $t->write($file, "\0" x -s $file); }],
);

subtest(
    "no errors" => sub {
        my $t = setup();
        is(scalar($t->nums()), 3, "three backups");
        $t->nightly(3);
        is($?, 0, "exit status");
        $t->backupsOk("unchanged after three nights");
        my $before = $t->poolFiles();
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        $t->nightly(3);
        cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are still removed");
        $t->backupsOk("the other backups are complete");
    }
);

subtest(
    "disk full while the counts are updated" => sub {
        my $t = setup();
        $t->runDiskFull("BackupPC_refCountUpdate", "-h", "h1", "-f");
        is(
            scalar(
                grep { -s $_ < 5 } glob("$t->{dir}/data/pc/h1/refCnt/poolCnt.* $t->{dir}/data/pc/h1/*/refCnt/poolCnt.*")
            ),
            0,
            "no empty count files"
        );
        $t->nightly(3);
        $t->backupsOk("all backups are complete after three nights");
    }
);

foreach my $damage ( @Damage ) {
    my($name, $code) = @$damage;
    subtest(
        "totals of a host: $name files" => sub {
            my $t = setup();
            $code->($t, $_) foreach ( glob("$t->{dir}/data/pc/h1/refCnt/poolCnt.1.*") );
            $t->nightly(3);
            $t->backupsOk("all backups are complete after three nights");
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
            my $before = $t->poolFiles();
            $t->nightly(3);
            cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are removed again");
        }
    );
    subtest(
        "counts of one backup: $name files" => sub {
            my $t = setup();
            $code->($t, $_) foreach ( glob("$t->{dir}/data/pc/h1/0/refCnt/poolCnt.1.*") );
            $t->client("new" => "new\n");
            $t->dump("-i");
            $t->nightly(3);
            $t->backupsOk("all backups are complete after three nights");
        }
    );
}

subtest(
    "BackupPC_fsck can't update the counts" => sub {
        plan(skip_all => "root can write to each directory") if ( $> == 0 );
        my $t      = setup();
        my $refCnt = "$t->{dir}/data/pc/h1/refCnt";
        $t->stopServer();
        my $before = $t->poolFiles();
        $t->write($_, "") foreach ( glob("$refCnt/poolCnt.1.*") );
        chmod(0500, $refCnt);
        $t->run("BackupPC_fsck");
        isnt($?, 0, "exit status");
        is(scalar($t->poolFiles()), $before, "no pool files are removed");
        chmod(0700, $refCnt);
        $t->run("BackupPC_fsck");
        is($?, 0, "the next run is successful");
    }
);

subtest(
    "no hosts file" => sub {
        my $t = setup();
        rename("$t->{dir}/conf/hosts", "$t->{dir}/conf/hosts.save");
        $t->nightly(3);
        rename("$t->{dir}/conf/hosts.save", "$t->{dir}/conf/hosts");
        $t->backupsOk("all backups are complete after three nights");
    }
);

subtest(
    "interrupted backup, and the client is switched off" => sub {
        my $t  = setup();
        my $pc = "$t->{dir}/data/pc/h1";
        $t->pipe(sub { exec("cp", "-a", "$pc/refCnt", "$t->{dir}/refCnt.before") });
        $t->client(map { ("dir$_/file", "interrupted $_\n") } 1 .. 10);
        my $num = $t->dump("-i");
        #
        # As if BackupPC_dump had been killed after the transfer
        #
        $t->pipe(sub { exec("sh", "-c", "rm -r $pc/refCnt; mv $t->{dir}/refCnt.before $pc/refCnt") });
        unlink(glob("$pc/$num/refCnt/poolCnt.*"));
        $t->write("$pc/$num/refCnt/needFsck.dump", "");
        $t->nightly(3);
        $t->backupsOk("all backups are complete after three nights");
        is(scalar(glob("$pc/$num/refCnt/needFsck*")), undef, "the fsck request is done");
    }
);

#
# The pool file with the attributes of a directory of backup 0
#
sub attribFile
{
    my($t, $name) = @_;
    my($attrib) = glob("$t->{dir}/data/pc/h1/0/f*/f$name/attrib_*");
    my($digest) = $attrib =~ /attrib_(\w+)/;
    my($file)   = grep {m{/\Q$digest\E$}} $t->poolFiles();
    return $file;
}

subtest(
    "attributes of a directory can't be read for some time" => sub {
        plan(skip_all => "root can read each file") if ( $> == 0 );
        foreach my $request ( 0, 1 ) {
            my $t    = setup();
            my $file = attribFile($t, "dir12");
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1);
            chmod(0, $file);
            #
            # also without the previous counts, as after an interrupted backup
            #
            unlink(glob("$t->{dir}/data/pc/h1/0/refCnt/poolCnt.*")) if ( $request );
            $t->run("BackupPC_refCountUpdate", "-h", "h1", "-F");
            is($? >> 8, 1, "exit status");
            $t->client("new" => "new\n");
            $t->dump("-i");
            my $before = $t->poolFiles();
            $t->nightly(3);
            is(scalar($t->poolFiles()), $before, "no files are removed");
            chmod(0444, $file);
            $t->nightly(3);
            cmp_ok(scalar($t->poolFiles()), "<", $before, "later, unused pool files are removed");
            $t->backupsOk("all backups are complete");
        }
    }
);

subtest(
    "attributes of a directory are lost" => sub {
        my $t    = setup();
        my $file = attribFile($t, "dir12");
        unlink($file);
        $t->run("BackupPC_refCountUpdate", "-h", "h1", "-F");
        is($? >> 8, 2, "exit status");
        $t->client("new" => "new\n");
        $t->dump("-i");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1);
        my $before = $t->poolFiles();
        $t->nightly(3);
        cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are still removed");
        delete($t->{expected}{0}{"dir12/file"});
        $t->backupsOk("nothing else is lost");
    }
);

subtest(
    "the reference counts of a backup can't be listed" => sub {
        plan(skip_all => "root can read each directory") if ( $> == 0 );
        my $t   = setup();
        my $dir = "$t->{dir}/data/pc/h1/0/refCnt";
        foreach my $mode ( 0300, 0400, 0 ) {
            chmod($mode, $dir);
            $t->run("BackupPC_refCountUpdate", "-h", "h1", "-F");
            is($? >> 8, 1, sprintf("exit status with mode %04o", $mode));
            $t->nightly(3);
            chmod(0700, $dir);
            $t->nightly(3);
            $t->backupsOk("all backups are complete");
        }
    }
);

#
# Another program that has the mutex of a host
#
sub lock
{
    my($t, $host) = @_;
    defined(my $pid = open(my $fh, "-|")) or die("Can't fork: $!\n");
    if ( !$pid ) {
        exec(
            $^X,
            "-I$t->{dir}/install/lib",
            "-MBackupPC::Lib",
            "-e",
            '$| = 1; my $b = BackupPC::Lib->new; $b->ServerConnect("localhost", 0);'
              . 'print(scalar($b->ServerMesg("hostMutex " . $b->uriEsc($ARGV[0]) . " -1 test"))); sleep(300);',
            $host
        );
    }
    like(scalar(<$fh>), qr/^ok/, "host is locked");
    return ($pid, $fh);
}

foreach my $files ( [], [""], ["", "refCnt"], ["", "refCnt", "refCnt/needFsck.newDir"] ) {
    subtest(
        "BackupPC_dump is interrupted after it renamed the last backup, new files: " . scalar(@$files) => sub {
            my $t  = setup();
            my $pc = "$t->{dir}/data/pc/h1";
            rename("$pc/2", "$pc/3");
            foreach my $file ( @$files ) {
                $file =~ /needFsck/ ? $t->write("$pc/2/$file", "") : mkdir("$pc/2/$file");
            }
            $t->write("$pc/refCnt/needFsck.test", "");
            my $before = $t->poolFiles();
            $t->nightly(3);
            $t->run("BackupPC_refCountUpdate", "-h", "h1", "-F");
            is($?, 0, "exit status");
            $t->nightly(3);
            is(scalar($t->poolFiles()), $before, "no files are removed");
        }
    );
}

subtest(
    "a directory of a backup can't be read for some time" => sub {
        plan(skip_all => "root can read each directory") if ( $> == 0 );
        my $t = setup();
        my($dir) = glob("$t->{dir}/data/pc/h1/0/f*/fdir12");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1);
        my $before = $t->poolFiles();
        foreach my $mode ( 0, 0111, 0444 ) {
            chmod($mode, $dir);
            $t->write("$t->{dir}/data/pc/h1/0/refCnt/needFsck.test", "");
            $t->run("BackupPC_refCountUpdate", "-h", "h1");
            is($? >> 8, 1, sprintf("exit status with mode %04o", $mode));
            $t->nightly(3);
            is(scalar($t->poolFiles()), $before, "no files are removed");
        }
        chmod(0700, $dir);
        $t->nightly(3);
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "the directory of an old backup doesn't exist" => sub {
        my $t = setup();
        $t->pipe(sub { exec("rm", "-r", "$t->{dir}/data/pc/h1/0") });
        $t->run("BackupPC_refCountUpdate", "-h", "h1", "-f");
        is($?, 0, "exit status");
        my $before = $t->poolFiles();
        $t->nightly(3);
        cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are removed");
        $t->backupsOk("the other backups are complete", 1, 2);
    }
);

subtest(
    "a host without any backups" => sub {
        my $t = setup();
        $t->write("$t->{dir}/conf/hosts", $t->read("$t->{dir}/conf/hosts") . "h2\t0\tnobody\t\n");
        $t->stopServer();
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        my $before = $t->poolFiles();
        $t->run("BackupPC_fsck");
        is($?, 0, "exit status");
        cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are removed");
        $t->backupsOk("the other backups are complete");
    }
);

subtest(
    "the counts of one backup can't be written" => sub {
        plan(skip_all => "root can write to each directory") if ( $> == 0 );
        my $t   = setup();
        my $dir = "$t->{dir}/data/pc/h1/0/refCnt";
        $t->write("$dir/needFsck.test", "");
        $t->write($_,                   "") foreach ( glob("$dir/poolCnt.1.*") );
        chmod(0500, $dir);
        $t->client("new" => "new\n");
        $t->dump("-i");
        $t->nightly(3);
        $t->backupsOk("all backups are complete after three nights");
        chmod(0700, $dir);
        $t->nightly();
        is(scalar(glob("$t->{dir}/data/pc/h1/refCnt/needFsck*")), undef, "repaired in the next night");
        $t->backupsOk("all backups are complete");
    }
);

foreach my $lines ( 0 .. 2 ) {
    subtest(
        "only $lines of 3 backups can be read from the list" => sub {
            my $t    = setup();
            my $file = "$t->{dir}/data/pc/h1/backups";
            my $list = $t->read($file);
            $t->write($file, join("", map({"$_\n"} (split(/\n/, $list))[0 .. $lines - 1])));
            $t->write("$t->{dir}/data/pc/h1/2/refCnt/needFsck.test", "");
            $t->nightly(3);
            $t->run("BackupPC_refCountUpdate", "-h", "h1", "-F");
            like($t->{output}, qr/isn't in the list of backups/, "message");
            $t->nightly(3);
            $t->write($file, $list);
            $t->backupsOk("all backups are complete after three nights");
        }
    );
}

subtest(
    "damaged counts of a backup without any differences" => sub {
        my $t = setup();
        $t->dump("-i") foreach ( 1, 2 );
        my($dir) = map {m{(.*)/}} glob("$t->{dir}/data/pc/h1/*/refCnt/noPoolCntOk");
        ok($dir, "there is such a backup") || return;
        $t->write("$dir/poolCnt.1.00", "damaged");
        $t->run("BackupPC_refCountUpdate", "-h", "h1", "-o", 0);
        is($?, 0, "the counts are repaired");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        my $before = $t->poolFiles();
        $t->nightly(3);
        cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are removed");
        $t->backupsOk("the other backups are complete");
    }
);

subtest(
    "a missing pool file doesn't keep BackupPC_fsck from removing unused ones" => sub {
        my $t = setup();
        $t->stopServer();
        my @files = $t->poolFiles();
        my($name, $dir) = ("0" x 30 . "ab", "$t->{dir}/data/cpool/00/00");
        unlink($files[0]);
        $t->pipe(sub { exec("mkdir", "-p", $dir) });
        $t->write("$dir/$name", "unused");
        $t->run("BackupPC_fsck");
        ok(!-e "$dir/$name", "removed");
        is(scalar($t->poolFiles()), @files - 1, "no other files are removed");
    }
);

subtest(
    "the server isn't running" => sub {
        my $t    = setup();
        my $sock = "$t->{dir}/run/BackupPC.sock";
        ok(-e $sock, "the server was running");
        $t->stopServer();
        foreach my $left ( 1, 0 ) {
            #
            # the socket remains if the server was killed
            #
            if ( $left && !-e $sock ) {
                my $fh;
                socket($fh, PF_UNIX, SOCK_STREAM, 0) && bind($fh, sockaddr_un($sock))
                  or die("Can't create $sock: $!\n");
            } elsif ( !$left ) {
                unlink($sock);
            }
            $t->write("$t->{dir}/data/pc/h1/refCnt/needFsck.total", "");
            $t->nightly();
            ok(!-e "$t->{dir}/data/pc/h1/refCnt/needFsck.total", "the counts are updated");
        }
    }
);

subtest(
    "another program works on the host" => sub {
        my $t  = setup();
        my $pc = "$t->{dir}/data/pc/h1";
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        my $before = $t->poolFiles();
        my($pid, $fh) = lock($t, "h1");
        sleep(2);
        $t->write("$pc/refCnt/needFsck.total", "");
        $t->nightly();
        ok($t->{output} !~ /not removing any pool files/, "cleaned while another program updates the counts");
        $t->run("BackupPC_dump", "-e", "h1");
        isnt($?, 0, "no backups are expired");
        unlink("$pc/refCnt/needFsck.total");

        my $old = time - 2 * 86400;
        foreach my $file ( "$pc/1/refCnt/needFsck.dump", "$pc/refCnt/needFsck.total" ) {
            $t->write($file, "");
            utime($old, $old, $file);
            $t->nightly(3);
            is(scalar($t->poolFiles()), $before, "no pool files are removed if there is an old request");
            unlink($file);
        }

        #
        # The pool is cleaned once while a backup is running.  Unused files were marked above.
        #
        sleep(2);
        $t->write("$pc/1/refCnt/needFsck.dump", "");
        sleep(2);
        $t->nightly();
        cmp_ok(scalar($t->poolFiles()), "<", $before, "unused pool files are removed during a backup");
        $t->nightly();
        ok($t->{output} =~ /not removing any pool files/, "but not if it is running since the last cleaning");
        kill("KILL", $pid);
        close($fh);
        $t->backupsOk("the other backups are complete");
    }
);

subtest(
    "several count deltas" => sub {
        my $t       = setup();
        my $refCnt  = "$t->{dir}/data/pc/h1/2/refCnt";
        my($pool)   = $t->poolFiles();
        my($digest) = $pool =~ m{/([\da-f]{32})$};
        foreach my $last ( 0, 1 ) {
            #
            # a count is negative in between, or also at the end
            #
            $t->pipe(sub {
                exec($^X, "-I$t->{dir}/install/lib", "-MBackupPC::XS", "-e", <<'EOF', $refCnt, $digest, $last);
my($dir, $digest, $last) = @ARGV;
foreach my $delta ( -5, 5 - $last * 4 ) {
    my $count = BackupPC::XS::PoolRefCnt::new();
    $count->incr(pack("H*", $digest), $delta);
    $count->write(sprintf("%s/poolCntDelta_1_0_%d_1", $dir, $n++)) && die("can't write\n");
}
EOF
            });
            $t->run("BackupPC_refCountUpdate", "-h", "h1", "-o", 0);
            is($?, 0, "exit status");
            my $redo = $t->{output} =~ /redoing/ ? 1 : 0;
            is($redo, $last,
                $last ? "fsck if a count is negative at the end" : "no fsck if it's only negative in between");
        }
        $t->nightly(3);
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "host name with a space" => sub {
        my $t = setup();
        $t->write("$t->{dir}/conf/hosts", $t->read("$t->{dir}/conf/hosts") . "my\\ host\t0\tnobody\t\n");
        $t->stopServer();
        $t->startServer();
        mkdir("$t->{dir}/data/pc/my host");
        mkdir("$t->{dir}/data/pc/my host/refCnt");
        my $request = "$t->{dir}/data/pc/my host/refCnt/needFsck.total";
        $t->write($request, "");
        my($pid, $fh) = lock($t, "my host");
        $t->nightly();
        ok(-e $request, "not updated if the host is locked");
        kill("KILL", $pid);
        close($fh);
        $t->nightly();
        ok(!-e $request, "updated later");
    }
);

subtest(
    "the highest inode number can't be stored in the list of backups" => sub {
        plan(skip_all => "root can write to each directory") if ( $> == 0 );
        my $t = TestBackupPC->new();
        $t->client("file" => "first\n");
        $t->dump("-f");
        my $pc   = "$t->{dir}/data/pc/h1";
        my @list = split(/\t/, $t->read("$pc/backups"), -1);
        my($idx) = grep { $list[$_] =~ /^4\./ } 0 .. $#list;
        my $last = $list[$idx + 1];
        $list[$idx + 1] = 1;
        $t->write("$pc/backups",                join("\t", @list));
        $t->write("$pc/0/refCnt/needFsck.test", "");
        chmod(0500, $pc);
        $t->run("BackupPC_refCountUpdate", "-h", "h1");
        ok(-f "$pc/0/refCnt/needFsck.test", "the request stays");
        chmod(0750, $pc);
        $t->run("BackupPC_refCountUpdate", "-h", "h1");
        ok(!-f "$pc/0/refCnt/needFsck.test", "it is done later");
        cmp_ok((split(/\t/, $t->read("$pc/backups")))[$idx + 1], ">=", $last - 2, "inodeLast is corrected");
    }
);

done_testing();
