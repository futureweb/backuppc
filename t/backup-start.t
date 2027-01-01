#!/usr/bin/perl

# A backup that fails or is interrupted must not change the backups before.

use strict;
use warnings;

use File::Path;
use FindBin;
use Test::More;
use Fcntl qw(:flock);
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );

sub setup
{
    my $t = TestBackupPC->new();
    $t->client(map { ("dir$_/file", "first $_\n") } 1 .. 20);
    $t->dump("-f");
    foreach my $num ( 1, 2 ) {
        $t->client("dir$num/file" => "version $num\n", "new$num" => "new $num\n");
        $t->dump("-i");
    }
    return $t;
}

subtest(
    "backup fails without any files" => sub {
        my $t = setup();
        foreach my $try ( 1 .. 3 ) {
            $t->config("\$Conf{RsyncClientPath} = '$t->{dir}/missing';\n");
            is($t->dump("-i"),        undef,   "backup fails");
            is(join(" ", $t->nums()), "0 1 2", "the numbers don't change");
        }
        $t->backupsOk("the backups are unchanged");
        $t->config();
        $t->client("after" => "after\n");
        is($t->dump("-i"), 3, "number of the next backup");
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "the last backup has the keep flag" => sub {
        my $t = setup();
        $t->pipe(sub {
            exec($^X, "-I$t->{dir}/install/lib", "-MBackupPC::Lib", "-e",
                'my $b = BackupPC::Lib->new; my @b = $b->BackupInfoRead("h1"); $b[-1]{keep} = 1; $b->BackupInfoWrite("h1", @b);'
            );
        });
        $t->config("\$Conf{RsyncClientPath} = '$t->{dir}/missing';\n");
        $t->dump("-i");
        is(join(" ", $t->nums()), "0 1 2", "the numbers don't change");
        my $value = $t->pipe(sub {
            exec($^X, "-I$t->{dir}/install/lib", "-MBackupPC::Lib", "-e",
                'my $b = BackupPC::Lib->new; my @b = $b->BackupInfoRead("h1"); print($b[-1]{keep});');
        });
        is($value, 1, "the flag is still set");
        $t->backupsOk("the backups are unchanged");
    }
);

#
# BackupPC_dump is ended after each step that changes something.  Then there are three nights
# without another backup, and after that, the next backup.  $how is runKilled, runStopped or
# runFullAfter.
#
sub interrupted
{
    my($t, $how, $config) = @_;
    my(@wrong, $steps);
    my $every = $ENV{TEST_ALL_STEPS} ? 1 : 3;
    my $tar   = "$t->{dir}/install/bin/BackupPC_tarCreate";

    $t->save();
    my @nums = grep { $t->{expected}{$_} } $t->nums();
    for ( $steps = 1 ; $steps < 1000 ; $steps++ ) {
        $t->reset();
        $t->client("during" => "backup $steps\n");
        $t->config($config) if ( defined($config) );
        my $ended = $t->$how($steps, "BackupPC_dump", "-m", "-i", "h1");
        $t->config();
        #
        # a restore is either complete, or reports an error
        #
        foreach my $num ( @nums ) {
            $t->pipe(sub {
                open(STDOUT, ">", "/dev/null");
                exec($tar, "-m", "-h", "h1", "-n", $num, "-s", "*", "/");
            });
            push(@wrong, map {"directly after step $steps: $_"} $t->wrong($num)) if ( $? == 0 );
        }
        $t->nightly(3) if ( $steps % $every == 0 );
        $t->client("after" => "backup $steps\n");
        my $num = $t->dump("-i");
        if ( !defined($num) ) {
            push(@wrong, "after step $steps: the next backup failed: $t->{output}");
        } else {
            push(@wrong, map {"after step $steps: $_"} $t->wrong(@nums, $num));
        }
        my %listed = map { $_ => 1 } $t->nums();
        push(@wrong, map {"after step $steps: backup $_ isn't in the list"} grep { !$listed{$_} } @nums);
        last        if ( !$ended );
        $steps += 4 if ( $steps > 12 && $every > 1 );
    }
    cmp_ok($steps, ">", 3, "number of steps");
    is(scalar(@wrong), 0, "all backups are always complete");
    diag($_) foreach ( splice(@wrong, 0, 10) );
}

foreach my $how ( "runKilled", "runStopped", "runFullAfter" ) {
    my $full = $how eq "runFullAfter" && !TestBackupPC::which("prlimit");
    subtest(
        "$how after each step, differences to the last backup" => sub {
            plan(skip_all => "prlimit is not installed") if ( $full );
            interrupted(setup(), $how);
        }
    );

    subtest(
        "$how after each step, copy of the last backup" => sub {
            plan(skip_all => "prlimit is not installed") if ( $full );
            my $t = setup();
            $t->dump("-f");
            interrupted($t, $how);
        }
    );

    subtest(
        "$how after each step, backup fails without any files" => sub {
            plan(skip_all => "prlimit is not installed") if ( $full );
            my $t = setup();
            interrupted($t, $how, "\$Conf{RsyncClientPath} = '$t->{dir}/missing';\n");
        }
    );
}

subtest(
    "other programs after an interrupted start" => sub {
        my $t = setup();
        my(@wrong, $steps);
        $t->save();
        for ( $steps = 1 ; $steps < 1000 ; $steps++ ) {
            $t->reset();
            my $killed = $t->runKilled($steps, "BackupPC_dump", "-m", "-i", "h1");
            last if ( !$killed || $t->nums() > 3 && !(my @files = glob("$t->{dir}/data/pc/h1/backupRename.*")) );
            $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1);
            push(@wrong, "after step $steps: exit status $? of BackupPC_backupDelete") if ( $? );
            push(@wrong, map {"after step $steps and a deletion: $_"} $t->wrong(0, 2));
            $t->reset();
            $t->runKilled($steps, "BackupPC_dump", "-m", "-i", "h1");
            $t->run("BackupPC_dump", "-m", "-e", "h1");
            push(@wrong, map {"after step $steps and the expiry: $_"} $t->wrong(0, 1, 2));
            $t->reset();
            $t->runKilled($steps, "BackupPC_dump", "-m", "-i", "h1");
            $t->stopServer();
            $t->run("BackupPC_fsck", "-f");
            push(@wrong, "after step $steps, BackupPC_fsck: exit status $?: $t->{output}") if ( $? );
            push(@wrong, map {"after step $steps and BackupPC_fsck: $_"} $t->wrong(0, 1, 2));
            $t->startServer();
            $t->nightly(3);
            push(@wrong, map {"after step $steps, BackupPC_fsck, and three nights: $_"} $t->wrong(0, 1, 2));
        }
        cmp_ok($steps, ">", 3, "number of steps");
        is(scalar(@wrong), 0, "all backups are always complete");
        diag($_) foreach ( splice(@wrong, 0, 10) );
    }
);

subtest(
    "list of backups is missing after an interrupted start" => sub {
        plan(skip_all => "Time::ParseDate is not installed") if ( !eval { require Time::ParseDate; 1 } );
        my $t  = setup();
        my $pc = "$t->{dir}/data/pc/h1";
        my(@wrong, $steps, $cases);
        $t->save();
        for ( $steps = 1 ; $steps < 1000 ; $steps++ ) {
            $t->reset();
            $t->runKilled($steps, "BackupPC_dump", "-m", "-i", "h1");
            if ( !(my @files = glob("$pc/backupRename.*")) ) {
                last if ( $cases );
                next;
            }
            $cases++;
            unlink("$pc/backups");
            $t->run("BackupPC_fixupBackupSummary", "h1");
            my $num = $t->dump("-i");
            push(@wrong, "after step $steps: the next backup failed: $t->{output}") if ( !defined($num) );
            push(@wrong, map {"after step $steps: $_"} $t->wrong(0, 1, 2, $num || ()));
        }
        cmp_ok($cases, ">", 2, "number of steps");
        is(scalar(@wrong), 0, "the backups can be repaired");
        diag($_) foreach ( splice(@wrong, 0, 10) );
    }
);

subtest(
    "the list of backups can't be read for some time" => sub {
        plan(skip_all => "root can read each file") if ( $> == 0 );
        my $t    = setup();
        my $file = "$t->{dir}/data/pc/h1/backups";
        chmod(0, $file);
        is($t->dump("-i"), undef, "no backup");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 1);
        isnt($?, 0, "no deletion");
        $t->nightly(3);
        chmod(0600, $file);
        is(join(" ", $t->nums()), "0 1 2", "the list isn't changed");
        $t->backupsOk("all backups are complete");
    }
);

subtest(
    "older backups that don't depend on the interrupted one can be restored" => sub {
        my $t  = setup();
        my $pc = "$t->{dir}/data/pc/h1";
        $t->dump("-f");
        $t->client("new4" => "new 4\n");
        $t->dump("-i");
        my $last    = ($t->nums())[-1];
        my %noFill  = map { my @f = split(/\t/, $_); ($f[0] => $f[17]) } split(/\n/, $t->read("$pc/backups"));
        my($filled) = reverse(grep { !$noFill{$_} && $_ < $last } sort(keys(%noFill)));
        $t->write("$pc/backupRename.$last." . ($last + 1), "");
        foreach my $num ( $t->nums() ) {
            $t->pipe(sub {
                open(STDOUT, ">", "/dev/null");
                exec("$t->{dir}/install/bin/BackupPC_tarCreate", "-m", "-h", "h1", "-n", $num, "-s", "*", "/");
            });
            is($? ? 0 : 1, $num <= $filled ? 1 : 0, "backup $num");
        }
    }
);

subtest(
    "two programs undo the same rename" => sub {
        my $t    = setup();
        my $pc   = "$t->{dir}/data/pc/h1";
        my $undo = sub {
            $t->pipe(sub {
                exec($^X, "-I$t->{dir}/install/lib", "-MBackupPC::Lib", "-e",
                    'my $b = BackupPC::Lib->new; print(join("|", map({ $_ // "" } $b->BackupRenameRecover("h1"))));');
            });
        };
        rename("$pc/2", "$pc/3");
        mkdir("$pc/2");
        $t->write("$pc/backupRename.2.3", "");
        open(my $fh, "<", "$pc/backupRename.2.3");
        flock($fh, LOCK_EX);
        like($undo->(), qr/just starting/, "not if the program is still running");
        close($fh);
        like($undo->(), qr/^\|Renamed backup 3 back to 2/, "first one");
        $t->backupsOk("the backups are complete");
        is($undo->(), "", "second one");
        #
        # the second one has read the file before the first one is done
        #
        foreach my $exists ( 0, 1 ) {
            mkdir("$pc/3") if ( $exists );
            $t->write("$pc/backupRename.2.3", "");
            $undo->();
            unlink("$pc/backupRename.2.3");
            $t->backupsOk("nothing is removed");
        }
    }
);

subtest(
    "disk full at the start of a backup" => sub {
        my $t = setup();
        $t->runDiskFull("BackupPC_dump", "-m", "-i", "h1");
        $t->client("after" => "after\n");
        $t->dump("-i");
        $t->backupsOk("all backups are complete");
        is(scalar($t->nums()), 4, "four backups");
    }
);

subtest(
    "the list of backups always exists" => sub {
        my $t       = setup();
        my $missing = $t->pipe(sub {
            exec($^X, "-I$t->{dir}/install/lib", "-e", <<'EOF', "$t->{dir}/data/pc/h1/backups");
my $missing = 0;
BEGIN {
    no warnings;
    *CORE::GLOBAL::rename = sub { my $ret = CORE::rename($_[0], $_[1]); $missing++ if ( !-s $ARGV[0] ); $ret };
    *CORE::GLOBAL::unlink = sub { my $ret = CORE::unlink(@_);           $missing++ if ( !-s $ARGV[0] ); $ret };
}
use BackupPC::Lib;
my $bpc     = BackupPC::Lib->new();
my @backups = $bpc->BackupInfoRead("h1");
$bpc->BackupInfoWrite("h1", @backups);
print($missing);
EOF
        });
        is($missing,                                     0,       "also while it is written");
        is(join(" ", $t->nums()),                        "0 1 2", "list of backups");
        is($t->read("$t->{dir}/data/pc/h1/backups.old"), $t->read("$t->{dir}/data/pc/h1/backups"), "previous version");
    }
);

#
# If BackupPC_dump is killed, inodeLast in the list of backups is too low
#
subtest(
    "the last backup was killed, and contains new files" => sub {
        my $t = TestBackupPC->new();
        $t->client("file" => "first\n", "dir/file" => "first\n");
        $t->dump("-f");
        $t->client(map { ("new$_" => "new $_\n") } 1 .. 20);
        $t->dump("-i");
        my $setActive = sub {
            my($num, $prev) = @_;
            $t->pipe(sub {
                exec(
                    $^X,
                    "-I$t->{dir}/install/lib",
                    "-MBackupPC::Lib",
                    "-e",
                    'my $b = BackupPC::Lib->new; my %b = map { $_->{num} => $_ } my @b = $b->BackupInfoRead("h1"); $b{$ARGV[0]}{type} = "active"; $b{$ARGV[0]}{inodeLast} = $b{$ARGV[1]}{inodeLast}; $b->BackupInfoWrite("h1", @b);',
                    $num,
                    $prev
                );
            });
        };
        $setActive->(1, 0);
        delete($t->{expected}{1});
        my $num = $t->dump("-i");
        $t->pipe(sub { exec("sh", "-c", "rm $t->{dir}/client/new*") });
        $t->dump("-i");
        $t->backupsOk("the next backup is still complete after the files are deleted", 0, $num);

        #
        # The same if this can't be checked before the next backup
        #
      SKIP: {
            skip("root can read each directory", 4) if ( $> == 0 );
            $setActive->($num + 1, $num);
            my($dir) = glob("$t->{dir}/data/pc/h1/@{[$num + 1]}/f*/fdir");
            chmod(0, $dir);
            my $list = $t->read("$t->{dir}/data/pc/h1/backups");
            $t->run("BackupPC_dump", "-m", "-i", "h1");
            isnt($?, 0, "no backup if the last one can't be checked");
            is($t->read("$t->{dir}/data/pc/h1/backups"), $list, "nothing is changed");
            chmod(0750, glob("$t->{dir}/data/pc/h1/*/f*/fdir"));
            delete($t->{expected}{$num + 1});
            my $next = $t->dump("-i");
            ok($next, "it is repeated later");
            $t->backupsOk("all of them are complete", 0, $num, $next);
        }
    }
);

subtest(
    "the list of backups couldn't be written for the first backup" => sub {
        my $t = TestBackupPC->new();
        $t->config();
        $t->client("a" => "1\n");
        mkpath("$t->{dir}/data/pc/h1/0/refCnt");
        $t->write("$t->{dir}/data/pc/h1/0/backupInfo", "%backupInfo = ('num' => 0);\n");
        is($t->dump("-f"), 0, "the next backup works");
        $t->backupsOk("it is complete");
    }
);

subtest(
    "the list of backups is lost" => sub {
        my $t = TestBackupPC->new();
        $t->config();
        $t->client("a" => "1\n");
        $t->dump("-f");
        $t->client("b" => "2\n");
        $t->dump("-i");
        my $list = $t->read("$t->{dir}/data/pc/h1/backups");
        $t->write("$t->{dir}/data/pc/h1/backups", "");
        $t->client("c" => "3\n");
        is($t->dump("-i"), undef, "no backup");
        like($t->{output}, qr/backups is missing or empty/, "message");
        $t->run("BackupPC_fixupBackupSummary", "h1");
        my $num = $t->dump("-i");
        is($num, 2, "next backup after the repair") or diag($t->{output});
        $t->backupsOk("all backups");
    }
);

#
# The last backup is partial, and the one before isn't filled.  At the end of the next backup, the partial one is
# removed.  If this backup is stopped after that, no other backup must be removed.
#
foreach my $how ( "runKilled", "runStopped" ) {
    subtest(
        "$how after each step, the last backup is partial" => sub {
            my $t = setup();
            $t->write("$t->{dir}/cut.pl", <<'EOF');
my $n = 300000;
while ( $n > 0 && (my $r = sysread(STDIN, my $buf, $n < 65536 ? $n : 65536)) ) {
    syswrite(STDOUT, $buf);
    $n -= $r;
}
EOF
            my $rsync = TestBackupPC::which("rsync");
            $t->write("$t->{dir}/cutrsync", "#!/bin/sh\nexec 3<&0\n$rsync \"\$@\" <&3 | $^X $t->{dir}/cut.pl &\nwait \$!\n", 0755);
            $t->client("dir1/file" => "partial\n", "big" => join("", map { rand() } 1 .. 60000));
            $t->config("\$Conf{RsyncClientPath} = '$t->{dir}/cutrsync';\n");
            $t->dump("-i");
            $t->config();
            like($t->read("$t->{dir}/data/pc/h1/backups"), qr/^3\tpartial/m, "partial backup");
            interrupted($t, $how);
        }
    );
}

subtest(
    "the first backup is killed after each step" => sub {
        my $t = TestBackupPC->new();
        $t->{expected} = {};
        $t->client("a" => "1\n");
        $t->save();
        my @failed;
        for ( my $steps = 1 ; $steps < 1000 ; $steps++ ) {
            $t->reset();
            my $killed = $t->runKilled($steps, "BackupPC_dump", "-m", "-f", "h1");
            my $num    = $t->dump("-f");
            push(@failed, "after step $steps: $t->{output}") if ( !defined($num) || $t->wrong($num) );
            last                                             if ( !$killed );
            $steps += 4                                      if ( $steps > 12 && !$ENV{TEST_ALL_STEPS} );
        }
        is(scalar(@failed), 0, "the next one is always complete") or diag($failed[0]);
    }
);

done_testing();
