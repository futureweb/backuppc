#!/usr/bin/perl

# Deleting a backup must not change the other ones.

use strict;
use warnings;

use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );

#
# Number of steps to go on after a program was interrupted.  With 1, all steps are tested, which takes
# much longer.
#
my $Every = $ENV{TEST_ALL_STEPS} ? 1 : 5;

#
# Four backups.  In each one, other files are changed, so that the differences have to be
# merged if a backup is deleted.
#
sub setup
{
    my $t = TestBackupPC->new();
    $t->client(
        map {
            my $dir = $_; map { ("dir$dir/file$_", "first $dir $_\n") } 1 .. 150
        } 1 .. 3
    );
    $t->dump("-f");
    foreach my $num ( 1 .. 3 ) {
        my @files = (1 + ($num - 1) * 50 .. $num * 50);
        $t->client(
            map {
                my $dir = $_; map { ("dir$dir/file$_", "version $num $dir $_\n") } @files
            } 1 .. 3
        );
        $t->dump("-i");
    }
    return $t;
}

subtest(
    "no errors" => sub {
        my $t = setup();
        is(join(" ", $t->nums()), "0 1 2 3", "four backups");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
        is($?,                    0,       "exit status");
        is(join(" ", $t->nums()), "0 1 3", "the backup is deleted");
        $t->backupsOk("the other backups are unchanged");
    }
);

subtest(
    "deletion is stopped" => sub {
        my $t = setup();
        #
        # As the server does it: the parent process, which writes the log, gets a signal
        #
        defined(my $pid = open(my $fh, "-|")) or die("Can't fork: $!\n");
        if ( !$pid ) {
            open(STDERR, ">&STDOUT");
            exec("$t->{dir}/install/bin/BackupPC_backupDelete", "-m", "-L", "-h", "h1", "-n", 2);
        }
        while ( <$fh> ) {
            next if ( !/^__bpc_progress_state__ merge/ );
            kill("INT", $pid);
            last;
        }
        close($fh);
        sleep(2);
        $t->backupsOk("the older backups are unchanged", 0, 1);
        if ( grep { $_ == 2 } $t->nums() ) {
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
            is($?, 0, "repeated, exit status");
        }
        is(join(" ", $t->nums()), "0 1 3", "the backup is deleted");
        $t->backupsOk("the other backups are unchanged");
    }
);

subtest(
    "disk full" => sub {
        my $t = setup();
        $t->runDiskFull("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
        isnt($?, 0, "exit status");
        is(join(" ", $t->nums()), "0 1 2 3", "the backup is still in the list");
        $t->backupsOk("the other backups are unchanged", 0, 1, 3);
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
        is($?,                    0,       "repeated, exit status");
        is(join(" ", $t->nums()), "0 1 3", "the backup is deleted");
        $t->backupsOk("the other backups are unchanged");
    }
);

subtest(
    "several directories of a share" => sub {
        my $t = setup();
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 3, "-s", "$t->{dir}/client", "/dir1", "/dir2",
            "/dir3");
        is($?,                                            0, "exit status");
        is(scalar(grep {/^dir/} keys(%{$t->restore(3)})), 0, "the directories are deleted");
        $t->backupsOk("the older backups are unchanged", 0, 1, 2);
    }
);

subtest(
    "hardlinks" => sub {
        my $t = TestBackupPC->new();
        $t->client("a/file" => "first\n");
        link("$t->{dir}/client/a/file", "$t->{dir}/client/$_") foreach ( qw(link1 link2) );
        $t->dump("-f");
        foreach my $num ( 1 .. 3 ) {
            unlink("$t->{dir}/client/$_") foreach ( qw(a/file link1 link2) );
            $t->client("a/file" => "version $num\n");
            link("$t->{dir}/client/a/file", "$t->{dir}/client/$_") foreach ( qw(link1 link2) );
            $t->dump("-i");
        }
        $t->backupsOk("before the deletion");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
        $t->backupsOk("the other backups are unchanged");
    }
);

#
# A small backup with everything that matters for a merge: changed, new and deleted files and
# directories, and hardlinks
#
sub setupSmall
{
    my $t    = TestBackupPC->new();
    my $c    = "$t->{dir}/client";
    my $link = sub { unlink("$c/$_[1]"); link("$c/$_[0]", "$c/$_[1]"); };

    $t->client(map { ($_ => "first $_\n") } qw(a b dir/c dir/d gone/e gone/sub/f old/g));
    $link->("old/g", "old/link");
    $link->("b",     "dir/link");
    $t->dump("-f");
    $t->client("a" => "version 1 a\n", "new1" => "new 1\n", "dir/c" => "version 1 c\n");
    $t->dump("-i");
    $t->client("b" => "version 2 b\n", "new2" => "new 2\n", "dir2/h" => "new 2 h\n", "dir2/sub/i" => "new 2 i\n");
    $t->client("linked/j" => "j\n");
    $link->("linked/j", "linked/k");
    $link->("linked/j", "dir/l");
    $t->pipe(sub { exec("rm", "-r", "$c/gone") });
    $t->dump("-i");
    $t->client("a" => "version 3 a\n", "dir/d" => "version 3 d\n", "new2" => "version 3 new2\n");
    $t->pipe(sub { exec("rm", "-r", "$c/dir2", "$c/linked") });
    $t->client("new3" => "new 3\n");
    $t->dump("-i");
    $t->save();
    return $t;
}

#
# End BackupPC_backupDelete after each step.  Then either repeat the deletion, or make the next
# backup, which has to finish the deletion before.
#
sub interrupted
{
    my($t, $num, $next, @args) = @_;
    my @rest = grep { @args || $_ != $num } $t->nums();
    my(@wrong, $steps);

    for ( $steps = 1 ; $steps < 1000 ; $steps += $Every ) {
        $t->reset();
        my $killed = $t->runKilled($steps, "BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num, @args);
        push(@wrong, map {"after step $steps, $_"} $t->wrong(grep { $_ < $num } @rest));
        $t->nightly(3) if ( $steps % 2 == 0 );
        if ( $next eq "backup" ) {
            $t->client("after" => "backup $steps\n");
            push(@rest, $t->dump("-i") || 0);
        } elsif ( $killed ) {
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num, @args);
            push(@wrong, "after step $steps, repeated: exit status $?") if ( $? && grep { $_ == $num } $t->nums() );
        }
        push(@wrong, map {"after step $steps and the next $next, $_"} $t->wrong(grep { $_ != $num } @rest));
        push(@wrong, "after step $steps and the next $next, backup $num is still in the list")
          if ( !@args && grep { $_ == $num } $t->nums() );
        pop(@rest) if ( $next eq "backup" );
        last       if ( !$killed );
    }
    cmp_ok($steps, ">", 10, "number of steps");
    is(scalar(@wrong), 0, "the other backups are always complete");
    diag($_) foreach ( splice(@wrong, 0, 10) );
}

foreach my $num ( 2, 3 ) {
    foreach my $next ( "deletion", "backup" ) {
        #
        # the next backup gets the number of the deleted one if that was the last one
        #
        next if ( $num == 3 && $next eq "backup" );
        subtest(
            "backup $num is deleted, interrupted after each step, next $next" => sub {
                interrupted(setupSmall(), $num, $next);
            }
        );
    }
}

subtest(
    "last backup is deleted, interrupted after each step, next backup" => sub {
        my $t = setupSmall();
        my(@wrong, $steps);
        for ( $steps = 1 ; $steps < 1000 ; $steps += $Every ) {
            $t->reset();
            my $killed = $t->runKilled($steps, "BackupPC_backupDelete", "-m", "-h", "h1", "-n", 3);
            delete($t->{expected}{3});
            $t->client("after" => "backup $steps\n");
            $t->dump("-i");
            push(@wrong, map {"after step $steps, $_"} $t->wrong($t->nums()));
            push(@wrong, "after step $steps: backups " . join(" ", $t->nums())) if ( $t->nums() != 4 );
            last if ( !$killed );
        }
        is(scalar(@wrong), 0, "all backups are always complete");
        diag($_) foreach ( splice(@wrong, 0, 10) );
    }
);

subtest(
    "directories of a share are deleted, interrupted after each step" => sub {
        my $t = setupSmall();
        interrupted($t, 3, "deletion", "-s", "$t->{dir}/client", "/dir", "/old");
    }
);

subtest(
    "directories with different parents, and with new files beside them" => sub {
        my $t = TestBackupPC->new();
        $t->client(map { ($_ => "first $_\n") } qw(a/x p/d/y q/r/s/z q/other));
        $t->dump("-f");
        $t->client("p/new" => "new\n", "q/r/new" => "new\n", "a/new" => "new\n", "p/newdir/sub/f" => "new\n");
        $t->dump("-i");
        $t->client("p/new2" => "new 2\n");
        $t->dump("-i");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2, "-s", "$t->{dir}/client", "/a", "/p/d", "/q/r/s",
            "/p/newdir");
        is($?, 0, "exit status");
        $t->backupsOk("the older backups are unchanged", 0, 1);
        is(
            join(" ", sort(grep { -1 == index($_, "new") } keys(%{$t->restore(2)}))),
            "p q q/other q/r",
            "the directories are deleted"
        );
    }
);

subtest(
    "a directory of an older backup, with files beside it that were created later" => sub {
        my $t = TestBackupPC->new();
        $t->client(map { ($_ => "first $_\n") } qw(p/d/x p/d/y p/other));
        $t->dump("-f");
        $t->client("p/d/x" => "second\n");
        $t->dump("-i");
        $t->client("p/d/x" => "third\n", "p/new" => "new\n", "p/newdir/f" => "new\n", "new" => "new\n");
        $t->dump("-i");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1, "-s", "$t->{dir}/client", "/p/d");
        is($?, 0, "exit status");
        $t->backupsOk("the other backups are unchanged", 0, 2);
        is(join(" ", sort(grep {m{^(new|p/new)}} keys(%{$t->restore(1)}))),
            "", "the new files don't appear in the older backup");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1, "-s", "$t->{dir}/client", "/p/newdir");
        is(join(" ", sort(grep {m{^(new|p/new)}} keys(%{$t->restore(1)}))), "", "nor if they are deleted");
        $t->nightly(3);
        $t->backupsOk("the other backups are unchanged", 0, 2);
    }
);

foreach my $other ( 1, 3 ) {
    subtest(
        "deletion of backup 2 is interrupted after each step, then backup $other is deleted" => sub {
            my $t    = setupSmall();
            my @rest = grep { $_ != 2 && $_ != $other } $t->nums();
            my(@wrong, $steps);
            for ( $steps = 1 ; $steps < 1000 ; $steps += $Every ) {
                $t->reset();
                my $killed = $t->runKilled($steps, "BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
                last if ( !$killed );
                $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $other);
                push(@wrong, map {"after step $steps, $_"} $t->wrong(@rest));
                $t->run("BackupPC_dump", "-m", "-e", "h1");
                my $list = join(" ", $t->nums());
                push(@wrong, "after step $steps, backups $list") if ( $list !~ /^(@rest|@rest $other|0 3)$/ );
                push(@wrong, map {"after step $steps and the expiry, $_"} $t->wrong(@rest));
            }
            cmp_ok($steps, ">", 10, "number of steps");
            is(scalar(@wrong), 0, "the other backups are always complete");
            diag($_) foreach ( splice(@wrong, 0, 10) );
        }
    );
}

subtest(
    "a hardlink outside of the deleted directory" => sub {
        my $t = TestBackupPC->new();
        $t->client("dir/sub/f" => "contents\n", "other" => "other\n");
        link("$t->{dir}/client/dir/sub/f", "$t->{dir}/client/outside");
        $t->dump("-f");
        $t->client("other" => "changed\n");
        $t->dump("-i");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1, "-s", "$t->{dir}/client", "/dir");
        is($t->restore(1)->{outside}, "contents\n", "the other link");
        $t->nightly(3);
        is($t->restore(1)->{outside}, "contents\n", "also after three nights");
        $t->backupsOk("the older backup is unchanged", 0);
    }
);

foreach my $num ( 2, 3 ) {
    subtest(
        "a directory of backup " . ($num - 1) . " or $num isn't writable" => sub {
            plan(skip_all => "root can write to each directory") if ( $> == 0 );
            foreach my $where ( $num - 1, $num ) {
                my $t    = setupSmall();
                my @rest = grep { $_ != $num } $t->nums();
                my($dir) = glob("$t->{dir}/data/pc/h1/$where/f*/fdir");
                ok($dir, "directory in backup $where") || next;
                chmod(0500, $dir);
                $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num);
                isnt($?, 0, "exit status");
                $t->backupsOk("older backups", grep { $_ < $num } @rest);
                $t->nightly(3);
                $t->backupsOk("older backups, three nights later", grep { $_ < $num } @rest);
                chmod(0700, $dir);
                $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num);
                is($?,                    0,       "repeated, exit status");
                is(join(" ", $t->nums()), "@rest", "the backup is deleted");
                $t->backupsOk("the other backups");
            }
        }
    );
}

subtest(
    "one backup can't be deleted by the expiry" => sub {
        plan(skip_all => "root can write to each directory") if ( $> == 0 );
        my $t = setup();
        $t->dump("-f") foreach ( 1 .. 3 );
        my @nums = $t->nums();
        my($dir) = glob("$t->{dir}/data/pc/h1/2/f*/fdir1");
        chmod(0500, $dir);
        $t->config("\$Conf{IncrKeepCnt} = 0; \$Conf{IncrKeepCntMin} = 0; \$Conf{FullKeepCnt} = 1;\n");
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        my %left = map { $_ => 1 } $t->nums();
        ok($left{2}, "it is still in the list");
        cmp_ok(scalar(keys(%left)), "<", @nums - 1, "others are deleted nevertheless");
        chmod(0700, $dir);
        $t->backupsOk("the remaining backups", grep { $_ != 2 } $t->nums());
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        ok(!grep({ $_ == 2 } $t->nums()), "it is deleted later");
        $t->backupsOk("the remaining backups");
    }
);

subtest(
    "part of the backup can't be removed" => sub {
        plan(skip_all => "root can remove everything") if ( $> == 0 );
        my $t = setup();
        my($dir) = glob("$t->{dir}/data/pc/h1/0/f*");
        chmod(0500, $dir);
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        isnt($?, 0, "exit status");
        is(join(" ", $t->nums()), "0 1 2 3", "the backup is still in the list");
        chmod(0700, $dir);
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        is(join(" ", $t->nums()), "1 2 3", "repeated, the backup is deleted");
        $t->backupsOk("the other backups are unchanged");
    }
);

subtest(
    "expiry while the disk is full" => sub {
        my $t = setup();
        $t->config("\$Conf{IncrKeepCnt} = 1; \$Conf{IncrKeepCntMin} = 1; \$Conf{FullKeepCnt} = 1;\n");
        local $SIG{ALRM} = sub { die("timeout\n") };
        alarm(120);
        my $ok = eval { $t->runDiskFull("BackupPC_dump", "-m", "-e", "h1"); 1 };
        alarm(0);
        ok($ok, "no endless loop");
        #
        # backup 1 is removed, but it can still be in the list, since that couldn't be written
        #
        $t->backupsOk("the other backups are unchanged", 0, 2, 3);
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        cmp_ok(scalar($t->nums()), "<", 4, "expiry works again");
        $t->backupsOk("the other backups are unchanged");
    }
);

foreach my $num ( 2, 3 ) {
    subtest(
        "backup $num is deleted, and the disk is full after each step" => sub {
            plan(skip_all => "prlimit is not installed") if ( !TestBackupPC::which("prlimit") );
            my $t    = setupSmall();
            my @rest = grep { $_ != $num } $t->nums();
            my(@wrong, $steps);
            for ( $steps = 1 ; $steps < 1000 ; $steps += $Every ) {
                $t->reset();
                my $full = $t->runFullAfter($steps, "BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num);
                push(@wrong, map {"after step $steps, $_"} $t->wrong(grep { $_ < $num } @rest));
                $t->nightly(3) if ( $steps % 4 == 1 );
                if ( $full && $steps % 3 ) {
                    $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num);
                } elsif ( $full ) {
                    $t->run("BackupPC_dump", "-m", "-e", "h1");
                }
                push(@wrong, map {"after step $steps and the repetition, $_"} $t->wrong(@rest));
                push(@wrong, "after step $steps, backup $num is still in the list")
                  if ( grep { $_ == $num } $t->nums() );
                last if ( !$full );
            }
            cmp_ok($steps, ">", 10, "number of steps");
            is(scalar(@wrong), 0, "the other backups are always complete");
            diag($_) foreach ( splice(@wrong, 0, 10) );
        }
    );
}

subtest(
    "the only backup is deleted, interrupted after each step, next backups" => sub {
        my $t = TestBackupPC->new();
        $t->client("a" => "first\n", "dir/b" => "first\n");
        $t->dump("-f");
        $t->save();
        my(@wrong, $steps);
        for ( $steps = 1 ; $steps < 1000 ; $steps += $Every ) {
            $t->reset();
            my $killed = $t->runKilled($steps, "BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
            delete($t->{expected}{0});
            $t->client("after" => "backup $steps\n");
            my @new = ($t->dump("-i"));
            $t->client("after" => "backup $steps again\n");
            push(@new, $t->dump("-i"));
            $t->run("BackupPC_dump", "-m", "-e", "h1");
            push(@wrong, "after step $steps, backups " . join(" ", $t->nums()) . " instead of @new")
              if ( join(" ", $t->nums()) ne "@new" );
            push(@wrong, map {"after step $steps, $_"} $t->wrong(@new));
            last if ( !$killed );
        }
        is(scalar(@wrong), 0, "the new backups are complete");
        diag($_) foreach ( splice(@wrong, 0, 10) );
    }
);

subtest(
    "a file, and a hardlink, of a share are deleted" => sub {
        my $t = TestBackupPC->new();
        $t->client(map { ($_ => "first $_\n") } qw(dir/file dir/other link1 x));
        link("$t->{dir}/client/link1", "$t->{dir}/client/dir/link2");
        $t->dump("-f");
        $t->client("x" => "second\n");
        $t->dump("-i");
        $t->client("x" => "third\n");
        $t->dump("-i");
        foreach my $path ( "/dir/file", "/link1" ) {
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2, "-s", "$t->{dir}/client", $path);
            is($?, 0, "exit status");
            $t->backupsOk("the older backups are unchanged", 0, 1);
            $t->nightly(3);
            $t->backupsOk("also after three nights", 0, 1);
        }
        my $left = $t->restore(2);
        is(join(" ", sort(keys(%$left))), "dir dir/link2 dir/other x", "the files are deleted");
        is($left->{"dir/link2"},          "first link1\n",             "the other link is complete");
    }
);

foreach my $where ( "f*/fdir", "inode/00" ) {
    subtest(
        "directory $where can't be read for some time" => sub {
            plan(skip_all => "root can read each directory") if ( $> == 0 );
            foreach my $num ( 1, 2 ) {
                my $t = setupSmall();
                my($dir) = glob("$t->{dir}/data/pc/h1/$num/$where");
                foreach my $mode ( 0, 0111, 0444 ) {
                    $t->reset();
                    chmod($mode, $dir) || next;
                    $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
                    isnt($?, 0, sprintf("exit status with mode %04o of backup $num", $mode));
                    $t->nightly(3);
                    chmod(0700, $dir);
                    $t->nightly(3);
                    $t->backupsOk("the other backups", 0, 1, 3);
                    $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
                    is(join(" ", $t->nums()), "0 1 3", "the backup is deleted");
                    $t->backupsOk("the other backups");
                }
            }
        }
    );
}

subtest(
    "expiry keeps unfilled backups" => sub {
        my $t = TestBackupPC->new();
        my $n = 0;
        $t->client(map { ("dir$_/file", "first $_\n") } 1 .. 5);
        my @types = qw(-f -f -i -i -f -i -f -i);
        foreach my $type ( @types ) {
            $n++;
            $t->client("dir1/file" => "version $n\n", "new$n" => "new $n\n");
            $t->dump($type);
        }
        #
        # one backup every three days
        #
        my $list = "$t->{dir}/data/pc/h1/backups";
        my @lines;
        foreach my $line ( split(/\n/, $t->read($list)) ) {
            my @fields = split(/\t/, $line, -1);
            $fields[2] = time - 3 * 86400 * (@types - 1 - $fields[0]);
            push(@lines, join("\t", @fields));
        }
        $t->write($list, join("", map {"$_\n"} @lines));
        my @unfilled = map { (split(/\t/, $_))[0] } grep { (split(/\t/, $_))[17] } @lines;
        cmp_ok(scalar(@unfilled), ">", 1, "unfilled backups");
        $t->config("\$Conf{FullKeepCnt} = 1; \$Conf{IncrKeepCnt} = 6;\n");
        $t->run("BackupPC_dump", "-m", "-e", "h1") foreach ( 1 .. 3 );
        my %left = map { $_ => 1 } $t->nums();
        is(join(" ", grep { $left{$_} } @unfilled), "@unfilled", "they are kept");
        cmp_ok(scalar(keys(%left)), "<", scalar(@types), "filled ones are deleted");
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "a partly deleted backup doesn't count for the expiry" => sub {
        plan(skip_all => "root can write to each directory") if ( $> == 0 );
        my $t = TestBackupPC->new();
        $t->client(map { ("dir$_/file", "first $_\n") } 1 .. 5);
        $t->dump("-f") foreach ( 1 .. 3 );
        my($dir) = glob("$t->{dir}/data/pc/h1/1/f*/fdir1");
        chmod(0500, $dir);
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1);
        isnt($?, 0, "exit status");
        $t->config("\$Conf{FullKeepCnt} = 1;\n");
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        is(join(" ", $t->nums()), "0 1 2", "the older one is kept");
        chmod(0700, $dir);
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        is(join(" ", $t->nums()), "0 2", "later, the other one is deleted");
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "an older backup can't be read" => sub {
        plan(skip_all => "root can read each directory") if ( $> == 0 );
        my $t = setupSmall();
        chmod(0, "$t->{dir}/data/pc/h1/1");
        $t->client("new4" => "new 4\n");
        my $num = $t->dump("-i");
        chmod(0750, "$t->{dir}/data/pc/h1/1");
        ok(defined($num), "the next backup is done nevertheless");
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "interrupted deletion of a backup with the keep flag, and with its log" => sub {
        my $t   = setupSmall();
        my $log = "$t->{dir}/data/pc/h1/XferLOG.3.z";
        $t->pipe(sub {
            exec($^X, "-I$t->{dir}/install/lib", "-MBackupPC::Lib", "-e",
                'my $b = BackupPC::Lib->new; my @b = $b->BackupInfoRead("h1"); $b[3]{keep} = 1; $b->BackupInfoWrite("h1", @b);'
            );
        });
        $t->save();
        foreach my $args ( [], ["-l"] ) {
            foreach my $steps ( 1, 3, 20 ) {
                $t->reset();
                $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 3);
                is(join(" ", $t->nums()), "0 1 2 3", "only with -f");
                $t->runKilled($steps, "BackupPC_backupDelete", "-m", "-f", @$args, "-h", "h1", "-n", 3);
                $t->run("BackupPC_dump", "-m", "-e", "h1");
                is(join(" ", $t->nums()), "0 1 2",        "the deletion is finished later");
                is(-f $log ? 1 : 0,       scalar(@$args), "log");
                $t->backupsOk("the other backups are complete");
            }
        }
    }
);

subtest(
    "backup gets the keep flag after its deletion was interrupted" => sub {
        my $t = setupSmall();
        $t->dump("-f");
        $t->runKilled(3, "BackupPC_backupDelete", "-m", "-h", "h1", "-n", 3);
        $t->pipe(sub {
            exec($^X, "-I$t->{dir}/install/lib", "-MBackupPC::Lib", "-e",
                'my $b = BackupPC::Lib->new; my @b = $b->BackupInfoRead("h1"); $b[3]{keep} = 1; $b->BackupInfoWrite("h1", @b);'
            );
        });
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        is(join(" ", $t->nums()), "0 1 2 3 4", "it isn't deleted");
        $t->backupsOk("the other backups are complete", 0, 1, 2, 4);
    }
);

#
# If a backup was interrupted, and deleted by the next one, a directory that was created later can be left in the
# backup before, without its own entry
#
foreach my $what ( "nothing", "a file that was created later", "a file" ) {
    subtest(
        "the backup before has a directory without attributes, which contains $what" => sub {
            my $t = TestBackupPC->new();
            $t->client("dir/file" => "first\n", "other/file" => "first\n");
            $t->dump("-f");
            $t->client("dir/file" => "version 1\n");
            $t->dump("-i");
            $t->client("dir/file" => "version 2\n", "other/later" => "version 2\n");
            $t->dump("-i");
            $t->client("dir/new/file" => "version 3\n");
            $t->dump("-i");

            my $pc    = "$t->{dir}/data/pc/h1";
            my($dir)  = glob("$pc/1/f*/fdir");
            my($from) = glob($what eq "a file" ? "$dir/attrib_*" : "$pc/1/f*/fother/attrib_*");
            mkdir("$dir/fnew") or die("Can't create $dir/fnew: $!\n");
            $from =~ s{.*/}{};
            $t->write("$dir/fnew/$from",            "") if ( $what ne "nothing" );
            $t->write("$pc/1/refCnt/needFsck.test", "");
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 2);
            is($?,                    0,       "exit status");
            is(join(" ", $t->nums()), "0 1 3", "the backup is deleted");
            if ( $what eq "a file" ) {
                is($t->restore(1)->{"dir/new/file"}, "version 1\n", "files are never removed");
            } else {
                $t->nightly(3);
                $t->backupsOk("the other backups are unchanged");
            }
        }
    );
}

subtest(
    "hardlinks in a directory with two attrib files" => sub {
        my $t = TestBackupPC->new();
        my $c = "$t->{dir}/client";
        $t->client("outside" => "contents\n", "dir/other" => "first\n");
        mkdir("$c/dir");
        link("$c/outside", "$c/dir/inside");
        $t->dump("-f");
        my $pc = "$t->{dir}/data/pc/h1";
        my($file) = glob("$pc/0/f*/fdir/attrib_*");
        $file =~ s{.*/}{};
        $t->client("dir/other" => "second\n");
        $t->dump("-i");
        #
        # as if the backup was interrupted before the previous attrib file was removed
        #
        my($dir) = glob("$pc/1/f*/fdir");
        $t->write("$dir/$file", "");
        utime(1, 1, "$dir/$file");
        $t->write("$pc/1/refCnt/needFsck.test", "");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1, "-s", $c, "/dir");
        is($t->restore(1)->{outside}, "contents\n", "the other link still has its contents");
        $t->client("file" => "new\n");
        $t->dump("-i");
        $t->nightly(3);
        $t->backupsOk("the other backups", 0, 2);
    }
);

#
# Backup 1 isn't filled, and has a directory that doesn't exist in 2, and that is created again in 3.  The
# information that its new files don't exist in 1 is stored in 2 or 3, although 2 doesn't have the directory.
#
sub setupAgain
{
    my $t  = TestBackupPC->new();
    my $rm = sub {
        my @list = @_; $t->pipe(sub {
            exec("rm", "-r", map {"$t->{dir}/client/$_"} @list);
        });
    };

    $t->client("file" => "first\n");
    $t->dump("-f");
    $t->client(map { ("$_/old" => "old\n", "$_/sub/old" => "old\n") } qw(dir dir2));
    $t->dump("-i");
    $rm->("dir", "dir2");
    $t->client("dir2" => "now it is a file\n");
    $t->dump("-i");
    $rm->("dir2");
    $t->client(map { ("$_/sub/new" => "new\n", "$_/keep" => "new\n") } qw(dir dir2));
    $t->dump("-i");
    $t->client(map { ("$_/later" => "later\n", "$_/sub/later" => "later\n", "$_/more/later" => "later\n") }
          qw(dir dir2));
    $t->dump("-i");
    $t->save();
    return $t;
}

subtest(
    "a directory that exists again after it was deleted" => sub {
        my $t = setupAgain();
        $t->backupsOk("before the deletion");
        foreach my $num ( 3, 2 ) {
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num);
            $t->backupsOk("$num is deleted");
        }
        $t->reset();
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 3, "-s", "$t->{dir}/client", "/dir/sub", "/dir2/sub");
        $t->backupsOk("a part of 3 is deleted", 0, 1, 2, 4);
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 3);
        $t->backupsOk("the rest is deleted");
    }
);

subtest(
    "the same, interrupted after each step" => sub {
        interrupted(setupAgain(), 3, "deletion");
    }
);

subtest(
    "a directory that was created later, and whose backups are deleted" => sub {
        my $t = TestBackupPC->new();
        $t->client("file" => "first\n");
        $t->dump("-f");
        $t->client("file" => "version 1\n", "was-file" => "version 1\n");
        $t->dump("-i");
        unlink("$t->{dir}/client/was-file");
        mkdir("$t->{dir}/client/$_") foreach ( qw(dir was-file) );
        $t->client("file" => "version 2\n");
        $t->dump("-i");
        $t->client("dir/later" => "later\n", "dir/sub/later" => "later\n", "was-file/later" => "later\n");
        $t->dump("-i");
        foreach my $num ( 2, 3 ) {
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", $num);
            $t->backupsOk("$num is deleted");
        }
        my @dirs = glob("$t->{dir}/data/pc/h1/1/f*/{fdir,fwas-file}");
        @dirs = grep { -e $_ } @dirs;
        is(scalar(@dirs), 0, "nothing of it is left in the last backup");
        $t->client("dir/new" => "new\n");
        $t->dump("-i");
        $t->nightly(3);
        $t->backupsOk("the next backup");
    }
);

subtest(
    "BackupPC 3 backups that depend on each other" => sub {
        plan(skip_all => "root can write to each directory") if ( $> == 0 );
        my $t  = TestBackupPC->new();
        my $pc = "$t->{dir}/data/pc/h1";
        my $list;
        foreach my $num ( 0 .. 2 ) {
            mkdir($pc);
            mkdir("$pc/$num");
            mkdir("$pc/$num/dir");
            $t->write("$pc/$num/dir/file", "");
            #
            # number, type, start and end time, 14 statistics (the 11th is the compression level), noFill, fillFromNum, mangle, xferMethod, level, charset, version
            #
            $list .= join("\t",
                $num, $num ? "incr" : "full",
                100 + $num, 101 + $num, (0) x 10, 3, 0, 0, $num ? 1 : 0,
                "", 1, "rsync", $num, "", "3.3.2") . "\n";
        }
        $t->write("$pc/backups", $list);
        $t->config("\$Conf{IncrKeepCnt} = 0; \$Conf{IncrKeepCntMin} = 0;\n");
        chmod(0500, "$pc/2/dir");
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        is(join(" ", $t->nums()), "0 1 2", "backup 1 isn't deleted if 2 can't be deleted");
        chmod(0700, "$pc/2/dir");
        $t->run("BackupPC_dump", "-m", "-e", "h1");
        is(join(" ", $t->nums()), "0", "both are deleted later");
    }
);

done_testing();
