#!/usr/bin/perl

# Incremental backups with tar move the previous attributes to the preceding backup.  Nothing of them must be
# lost if there are so many directories that they are written before the end, or if the program is killed.

use strict;
use warnings;

use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing()) if ( TestBackupPC::missing() );
require BackupPC::XS;
plan(skip_all => "a newer BackupPC::XS is required")
  if ( !BackupPC::XS::AttribCache->can("keepDeleted") );
my $tar = TestBackupPC::which("tar");
plan(skip_all => "GNU tar is required") if ( !$tar || `$tar --version` !~ /GNU tar/ );

my $t = TestBackupPC->new();
$t->config(<<"EOF");
\$Conf{XferMethod}      = 'tar';
\$Conf{TarShareName}    = ['$t->{dir}/client'];
\$Conf{TarClientPath}   = '$tar';
\$Conf{TarClientCmd}    = '\$tarPath -c -v -f - -C \$shareName+ --sort=name --totals';
\$Conf{TarFullArgs}     = '\$fileList+';
\$Conf{TarIncrArgs}     = '\$fileList+';
EOF

#
# More than 380 directories between two files of the same directory.  The first incremental backup is a copy of the
# full one; the next one stores the differences in it.
#
foreach my $num ( 0 .. 2 ) {
    $t->client("dir/a" => "created later\n") if ( $num == 2 );
    $t->client("dir/z" => "version $num\n", map { ("dir/sub/$_/file" => "version $num\n") } 1 .. 500);
    $t->dump($num ? "-i" : "-f");
}
$t->backupsOk("files that were created later don't appear in the previous backup");

#
# An interrupted program can leave a directory without an entry.  Later it is really created.
#
foreach my $name ( qw(new dir/new) ) {
    my($dir) = glob("$t->{dir}/data/pc/h1/2/f*");
    my $path = join("/", map {"f$_"} split(m{/}, $name));
    mkdir("$dir/$path") or die("Can't create $dir/$path: $!\n");
    $t->client("$name/file" => "new\n");
}
$t->dump("-i");
$t->backupsOk("neither do directories");

done_testing();
