#!/usr/bin/perl

# Errors of BackupPC_tarCreate, BackupPC_zipCreate, BackupPC_archiveHost and of restores with rsync have to be
# reported, since the result isn't complete.

use strict;
use warnings;

use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );

my $t = TestBackupPC->new();
$t->config();
$t->client(map { ($_ => "contents of $_\n") } qw(a b dir/c dir/d), "new\nline");
is($t->dump("-f"), 0, "backup");

sub status
{
    my($prog, @args) = @_;
    open(my $fh, "-|", "/bin/sh", "-c", '"$@" 2>/dev/null', "sh", "$t->{dir}/install/bin/$prog", @args) or die;
    binmode($fh);
    my $size = 0;
    while ( read($fh, my $data, 65536) ) {
        $size += length($data);
    }
    close($fh);
    return ($? >> 8, $size);
}

sub restore
{
    my(@files) = @_;
    my $dir = "$t->{dir}/target";
    system("rm", "-rf", $dir);
    mkdir($dir);
    my $list = join(", ", map {"\"$_\""} @files);
    $t->write("$t->{dir}/data/pc/h1/RestoreReq.1.1", <<"EOF");
%RestoreReq = (
    num => 0, hostSrc => 'h1', shareSrc => '$t->{dir}/client', pathHdrSrc => '/', hostDest => 'h1',
    shareDest => '$dir', pathHdrDest => '/', fileList => [$list], user => 'test', reqTime => 0,
);
EOF
    $t->run("BackupPC_restore", "-m", "localhost", "h1", "RestoreReq.1.1");
    return $t->tree($dir);
}

my @args    = ("-m", "-h", "h1", "-n", 0, "-s", "$t->{dir}/client");
my @archive = ("$t->{dir}/install/bin/BackupPC_tarCreate", "", "/bin/cat", "h1", 0, "/bin/cat", ".raw", "0000000", "$t->{dir}/out", 0, "*");
mkdir("$t->{dir}/out");
my $haveZip = eval { require Archive::Zip; 1 };

is((status("BackupPC_tarCreate",   @args, "/"))[0], 0, "tar");
is((status("BackupPC_zipCreate",   @args, "/"))[0], 0, "zip") if ( $haveZip );
is((status("BackupPC_archiveHost", @archive))[0],   0, "archive");
ok(-s "$t->{dir}/out/h1.0.tar.raw", "there is an archive");
my $all = $t->{expected}{0};
is_deeply(restore("/a", "/b", "/new\\nline"), {map { ($_ => $all->{$_}) } "a", "b", "new\nline"}, "restore");
unlike($t->{output}, qr/[1-9]\d* xferErrs|failed/, "without errors") or diag($t->{output});

#
# a second host, without the file b
#
$t->write("$t->{dir}/conf/hosts", $t->read("$t->{dir}/conf/hosts") . "h2\t0\ttest\t\n");
$t->stopServer();
$t->startServer();
unlink("$t->{dir}/client/b");
$t->run("BackupPC_dump", "-m", "-f", "h2");

#
# The pool file of one file is missing
#
my($file) = grep { my $c = $t->run("BackupPC_zcat", $_); $c eq "contents of b\n" } $t->poolFiles();
ok($file, "pool file of one file") && unlink($file);
is((status("BackupPC_tarCreate",   @args, "/"))[0], 1, "tar with an error");
is((status("BackupPC_zipCreate",   @args, "/"))[0], 1, "zip with an error") if ( $haveZip );
is((status("BackupPC_archiveHost", @archive))[0],   1, "archive with an error");
$t->write("$t->{dir}/data/pc/h1/ArchiveReq.1.1", <<"EOF");
%ArchiveReq = (
    archiveloc => '$t->{dir}/out2', parfile => 0, compression => '/bin/cat', compext => '.raw', splitsize => '0000000',
    host => 'h1', HostList => ['h1', 'h2'], BackupList => [0, 0], user => 'test', reqTime => 0,
);
EOF
$t->run("BackupPC_archive", "-m", "test", "h1", "ArchiveReq.1.1");
like($t->{output}, qr/^archive failed: failed for 1 of 2 hosts: h1 /m, "archive of two hosts with an error in the first one");
ok(-s "$t->{dir}/out2/h2.0.tar.raw", "the other host is archived");
is_deeply([sort(keys(%{restore("/a", "/b")}))], ["a"], "restore");
like($t->{output}, qr/[1-9]\d* xferErrs|failed/, "with an error") or diag($t->{output});

done_testing();
