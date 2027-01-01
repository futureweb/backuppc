#!/usr/bin/perl

# BackupPC_migrateV3toV4: the references to pool files, and errors

use strict;
use warnings;

use Digest::MD5;
use File::Basename;
use File::Path;
use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );

#
# Three full backups of BackupPC 3.3.1 without compression.  The files 1 to 10 were deleted before the last one.
#
sub setup
{
    my $t = TestBackupPC->new();
    $t->config("\$Conf{CompressLevel} = 0;\n\$Conf{PoolV3Enabled} = 1;\n");
    unshift(@INC, "$t->{dir}/install/lib");
    require BackupPC::Lib;
    my $bpc = BackupPC::Lib->new();
    my @list;
    foreach my $num ( 0 .. 2 ) {
        my $dir = "$t->{dir}/data/pc/h1/$num/" . $bpc->fileNameEltMangle("$t->{dir}/client");
        mkpath("$dir/fsub");
        $t->{expected}{$num} = {sub => "(directory)"};
        foreach my $i ( $num == 2 ? (11 .. 20) : (1 .. 20) ) {
            my $name = $i <= 10 ? "file$i" : "sub/file$i";
            my $data = "contents $i\n" x 20;
            my $pool = $bpc->MD52Path_v3($bpc->Buffer2MD5_v3(Digest::MD5->new(), length($data), \$data), 0);
            if ( !-f $pool ) {
                mkpath(dirname($pool));
                $t->write($pool, $data);
            }
            (my $path = "$dir/f$name") =~ s{fsub/}{fsub/f};
            link($pool, $path) or die("Can't link $path: $!\n");
            $t->{expected}{$num}{$name} = $data;
        }
        push(
            @list,
            {
                num       => $num, type => "full", startTime => time - 86400 * (20 - $num), endTime => time - 86400 * (20 - $num) + 60,
                nFiles    => 20, size => 4000, compress => 0, noFill => 0, level => 0, mangle => 1, xferMethod => "tar",
                version   => "3.3.1", inodeLast => 0
            }
        );
    }
    $bpc->BackupInfoWrite("h1", @list);
    return $t;
}

#
# The reference counts of each backup
#
sub refCounts
{
    my %cnt;
    foreach my $file ( glob("$_[0]->{dir}/data/pc/h1/*/refCnt/poolCnt.*") ) {
        my($num) = $file =~ m{/(\d+)/refCnt/};
        my $refs = BackupPC::XS::PoolRefCnt::new();
        $refs->read($file);
        my $idx = 0;
        while ( 1 ) {
            my($digest, $count);
            ($digest, $count, $idx) = $refs->iterate($idx);
            last if ( !defined($digest) );
            $cnt{"$num " . unpack("H*", $digest)} = $count if ( $count );
        }
    }
    return \%cnt;
}

sub migrate
{
    my($t, $run) = @_;
    $t->stopServer();
    $t->$run("BackupPC_migrateV3toV4", "-a", "-p");
    my $out = $t->{output};
    $t->startServer();
    return $out;
}

my $t = setup();
$t->save();

subtest(
    "references" => sub {
        $t->backupsOk("before");
        like(migrate($t, "run"), qr/converted backup/, "migration");
        $t->backupsOk("after");
        my $before = refCounts($t);
        cmp_ok(scalar(keys(%$before)), ">", 20, "there are reference counts");
        $t->run("BackupPC_refCountUpdate", "-h", "h1", "-o", "3");
        is_deeply($before, refCounts($t), "they are right");
        ok(!(grep { -d "$t->{dir}/data/pc/h1/$_.old" } 0 .. 2), "no old directories");
        $t->run("BackupPC_backupDelete", "-m", "-h", "h1", "-n", 0);
        $t->nightly(3);
        $t->backupsOk("after the first one was deleted", 1, 2);
    }
);

subtest(
    "disk full" => sub {
        $t->reset();
        like(migrate($t, "runDiskFull"), qr/got errors/, "migration with errors");
        $t->backupsOk("nothing is lost");
        like(migrate($t, "run"), qr/converted backup/, "the next time");
        $t->backupsOk("now it works");
        $t->nightly(3);
        $t->backupsOk("after the pool was cleaned");
    }
);

subtest(
    "a directory can't be read" => sub {
        plan(skip_all => "root can read each directory") if ( $> == 0 );
        $t->reset();
        my($dir) = glob("$t->{dir}/data/pc/h1/1/f*/fsub");
        chmod(0300, $dir);
        like(migrate($t, "run"), qr/got errors/, "migration with errors");
        chmod(0700, $dir);
        $t->backupsOk("nothing is lost");
        like(migrate($t, "run"), qr/converted backup/, "the next time");
        $t->backupsOk("now it works");
    }
);

done_testing();
