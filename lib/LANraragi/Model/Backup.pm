package LANraragi::Model::Backup;

use strict;
use warnings;
use utf8;

use Redis;
use Digest::SHA qw(sha256_hex);
use Fcntl qw(:flock);
use File::Temp qw(tempfile);
use Time::HiRes qw(gettimeofday);
use Mojo::JSON qw(decode_json encode_json);

use LANraragi::Model::Category;
use LANraragi::Model::Tankoubon;
use LANraragi::Utils::String   qw(trim_CRLF);
use LANraragi::Utils::Database qw(invalidate_cache set_title set_tags set_summary);
use LANraragi::Utils::Logging  qw(get_logger);
use LANraragi::Utils::Redis    qw(redis_decode redis_encode);
use LANraragi::Utils::Generic  qw(exec_with_lock_pure);
use LANraragi::Utils::RedisScript qw(evalsha_cached);
use LANraragi::Utils::TempFolder qw(get_temp);

#build_backup_JSON($job)
#Goes through the Redis archive IDs and builds a JSON string containing their metadata.
#If $job is provided (Minion job), progress will be reported via job notes.
sub build_backup_JSON {
    my ($job)  = @_;
    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Backup/Restore", "lanraragi" );

    # Basic structure of the backup object
    my %backup = (
        categories => [],
        archives   => [],
        tankoubons => [],
        stamps     => []
    );

    # Backup categories first
    my @cats       = LANraragi::Utils::Database::all_category_ids($redis);
    my $cat_count  = 0;
    my $total_cats = scalar @cats;

    # Parse the category list and add them to JSON.
    foreach my $key (@cats) {

        # Use an eval block in case decode_json fails. This'll drop the category from the backup,
        # But it's probably dinged anyways...
        eval {
            my %data = $redis->hgetall($key);
            my ( $name, $search, $archives ) = @data{qw(name search archives)};

            # redis-decode the name, and the search terms if they exist
            ( $_ = redis_decode($_) ) for ( $name, $search );

            my %category = (
                catid    => $key,
                name     => $name,
                search   => $search,
                pinned   => ($data{pinned} // 0) eq "1" ? 1 : 0,
                archives => decode_json($archives)
            );

            push @{ $backup{categories} }, \%category;
        };

        $logger->trace("Backing up category $key: $@");
        $cat_count++;

        # Report progress if job is provided
        if ($job) {
            $job->note(
                categories_processed => $cat_count,
                total_categories     => $total_cats,
                status               => "Processing categories..."
            );
        }
    }

    # Backup tanks
    my ( $total, $filtered, @tanks ) = LANraragi::Model::Tankoubon::get_tankoubon_list(-1);
    my $tank_count  = 0;
    my $total_tanks = scalar @tanks;

    foreach my $tank (@tanks) {

        my $tank_id       = %$tank{id};
        my $tank_title    = %$tank{name};
        my $tank_summary  = %$tank{summary} // "";
        my $tank_tags     = %$tank{tags}    // "";
        my @tank_archives = @{ %$tank{archives} };

        my %tank = (
            tankid   => $tank_id,
            name     => $tank_title,
            summary  => $tank_summary,
            tags     => $tank_tags,
            archives => \@tank_archives
        );

        push @{ $backup{tankoubons} }, \%tank;
        $tank_count++;

        # Report progress if job is provided
        if ($job) {
            $job->note(
                categories_processed => $cat_count,
                total_categories     => $total_cats,
                tankoubons_processed => $tank_count,
                total_tankoubons     => $total_tanks,
                status               => "Processing tankoubons..."
            );
        }
    }

    # Backup stamps
    my @stamp_ids = $redis->keys('STAMPS_*');

    foreach my $stamp_id (@stamp_ids) {
        eval {
            my %stamp_hash = $redis->hgetall($stamp_id);
            my ( $content, $position, $archive_id ) = @stamp_hash{qw(content position archive_id)};

            ( $_ = redis_decode($_) ) for ( $content, $position, $archive_id );
            ( $_ = trim_CRLF($_) )    for ( $content, $position, $archive_id );

            my %stamp = (
                stamp_id    => $stamp_id,
                content     => $content,
                position    => $position,
                archive_id  => $archive_id
            );

            $stamp{page} = 0 + $stamp_hash{page} if defined $stamp_hash{page};
            push @{ $backup{stamps} }, \%stamp;
        };

        $logger->trace("Backing up stamp $stamp_id: $@");
    }

    # Backup archives themselves next
    my @keys       = LANraragi::Utils::Database::all_archive_ids($redis);
    my $arc_count  = 0;
    my $total_arcs = scalar @keys;

    # Pipelined HMGET — fetch only the fields we need for backup, one round-trip instead of N.
    # Callback sig is (reply, error); use $_[0] for the arrayref of field values.
    my @hmget_results;
    my @fields = qw(name title tags summary thumbhash spreadstart stamps toc progress);
    for my $id (@keys) {
        $redis->hmget( $id, @fields, sub { push @hmget_results, [ $id, $_[0] ] } );
    }
    $redis->wait_all_responses;

    for my $pair (@hmget_results) {
        my ( $id, $values ) = @$pair;
        eval {
            my ( $name, $title, $tags, $summary, $thumbhash, $spreadstart, $stamps, $toc, $progress ) = @$values;

            ( $_ = redis_decode($_) ) for ( $name, $title, $tags, $summary, $toc );
            ( $_ = trim_CRLF($_) )    for ( $name, $title, $tags, $summary );

            # Backup all user-generated metadata, alongside the unique ID.
            my %arc = (
                arcid       => $id,
                title       => $title,
                tags        => $tags,
                summary     => $summary,
                thumbhash   => $thumbhash,
                filename    => $name,
                spreadstart => $spreadstart,
                stamps      => $stamps,
                toc         => $toc
            );

            $arc{progress} = $progress if defined($progress) && $progress =~ /\A[0-9]+\z/;
            push @{ $backup{archives} }, \%arc;
        };

        $logger->trace("Backing up archive $id: $@");
        $arc_count++;

        # Report progress every 100 archives if job is provided
        if ( $job && $arc_count % 100 == 0 ) {
            $job->note(
                categories_processed => $cat_count,
                total_categories     => $total_cats,
                tankoubons_processed => $tank_count,
                total_tankoubons     => $total_tanks,
                archives_processed   => $arc_count,
                total_archives       => $total_arcs,
                status               => "Processing archives..."
            );
        }

    }

    # Final progress update
    if ($job) {
        $job->note(
            categories_processed => $cat_count,
            total_categories     => $total_cats,
            tankoubons_processed => $tank_count,
            total_tankoubons     => $total_tanks,
            archives_processed   => $arc_count,
            total_archives       => $total_arcs,
            status               => "Finalizing backup..."
        );
    }

    $redis->quit();
    return encode_json \%backup;

}

sub _validate_restore_payload {
    my ($json) = @_;

    die "Invalid backup: root must be an object.\n" unless ref $json eq "HASH";

    for my $field (qw(categories archives)) {
        die "Invalid backup: '$field' must be an array.\n"
          unless ref $json->{$field} eq "ARRAY";
    }

    for my $field (qw(tankoubons stamps)) {
        $json->{$field} = [] unless exists $json->{$field};
        die "Invalid backup: '$field' must be an array.\n"
          unless ref $json->{$field} eq "ARRAY";
    }

    for my $category ( @{ $json->{categories} } ) {
        die "Invalid backup: every category must be an object.\n" unless ref $category eq "HASH";
        die "Invalid backup: category identifiers and names must be strings.\n"
          unless defined $category->{catid}
          && !ref $category->{catid}
          && defined $category->{name}
          && !ref $category->{name};
        die "Invalid backup: category identifier has an invalid format.\n"
          unless $category->{catid} =~ /^SET_\d{10}$/;
        die "Invalid backup: category archives must be an array.\n"
          unless ref $category->{archives} eq "ARRAY";
        for my $id ( @{ $category->{archives} } ) {
            die "Invalid backup: category archive identifier has an invalid format.\n"
              unless defined($id) && !ref($id) && ( $id =~ /^[a-f0-9]{40}$/i || $id =~ /^TANK_\d{10}$/ );
        }
        die "Invalid backup: category pinned must be 0 or 1.\n"
          if exists $category->{pinned} && (!defined $category->{pinned} || ref $category->{pinned} || $category->{pinned} !~ /\A[01]\z/);
        $category->{search} = "" unless defined $category->{search};
        die "Invalid backup: category search must be a string.\n" if ref $category->{search};
    }

    for my $tank ( @{ $json->{tankoubons} } ) {
        die "Invalid backup: every tankoubon must be an object.\n" unless ref $tank eq "HASH";
        die "Invalid backup: tankoubon identifiers and names must be strings.\n"
          unless defined $tank->{tankid}
          && !ref $tank->{tankid}
          && defined $tank->{name}
          && !ref $tank->{name};
        die "Invalid backup: tankoubon identifier has an invalid format.\n"
          unless $tank->{tankid} =~ /^TANK_\d{10}$/;
        die "Invalid backup: tankoubon archives must be an array.\n"
          unless ref $tank->{archives} eq "ARRAY";
        for my $id ( @{ $tank->{archives} } ) {
            die "Invalid backup: tankoubon archive identifier has an invalid format.\n"
              unless defined($id) && !ref($id) && $id =~ /^[a-f0-9]{40}$/i;
        }
        for my $field (qw(summary tags)) {
            $tank->{$field} = "" unless defined $tank->{$field};
            die "Invalid backup: tankoubon '$field' must be a string.\n" if ref $tank->{$field};
        }
    }

    for my $archive ( @{ $json->{archives} } ) {
        die "Invalid backup: every archive must be an object.\n" unless ref $archive eq "HASH";
        die "Invalid backup: archive identifiers must be strings.\n"
          unless defined $archive->{arcid} && !ref $archive->{arcid};
        die "Invalid backup: archive identifier has an invalid format.\n"
          unless $archive->{arcid} =~ /^[a-f0-9]{40}$/i;
        for my $field (qw(title tags summary)) {
            $archive->{$field} = "" unless defined $archive->{$field};
            die "Invalid backup: archive '$field' must be a string.\n" if ref $archive->{$field};
        }
        die "Invalid backup: archive progress must be a nonnegative integer.\n"
          if exists $archive->{progress} && (!defined $archive->{progress} || ref $archive->{progress} || $archive->{progress} !~ /\A[0-9]+\z/);
        for my $field (qw(thumbhash spreadstart stamps toc)) {
            die "Invalid backup: archive '$field' must be a string or null.\n"
              if defined $archive->{$field} && ref $archive->{$field};
        }
    }

    for my $archive (@{$json->{archives}}) {
        my $list = defined($archive->{stamps}) ? eval { decode_json(redis_encode($archive->{stamps})) } : [];
        die "Invalid backup: archive stamps must contain a JSON list of stamp IDs.\n"
            unless ref($list) eq 'ARRAY' && !grep { !defined($_) || ref($_) || !/\ASTAMPS_\d+_\d+\z/ } @$list;
        $archive->{stamp_ids} = $list;
    }

    for my $stamp ( @{ $json->{stamps} } ) {
        die "Invalid backup: every stamp must be an object.\n" unless ref $stamp eq "HASH";
        for my $field (qw(stamp_id content position archive_id)) {
            die "Invalid backup: stamp '$field' must be a string.\n"
              unless defined $stamp->{$field} && !ref $stamp->{$field};
        }
        die "Invalid backup: stamp identifier has an invalid format.\n"
          unless $stamp->{stamp_id} =~ /^STAMPS_\d+_\d+$/;
        die "Invalid backup: stamp archive identifier has an invalid format.\n"
          unless $stamp->{archive_id} =~ /^[a-f0-9]{40}$/i;
        die "Invalid backup: stamp page must be a nonnegative integer.\n"
            if exists $stamp->{page} && (!defined($stamp->{page}) || ref($stamp->{page}) || $stamp->{page} !~ /\A[0-9]+\z/);
    }

    return $json;
}

# The permanent lock inode is shared by this installation's workers.
# Its lifetime follows the process, while the Redis journal survives it.
sub restore_job {
    my ($json_data, $job) = @_;
    my $json = _validate_restore_payload(decode_json($json_data));
    my $dir = get_temp() . '/.restore';
    mkdir $dir, 0700 unless -d $dir;
    open my $lock, '>>', "$dir/lock" or die "Cannot open restore lock: $!\n";
    flock($lock, LOCK_EX | LOCK_NB) or die "Another backup restore is already running.\n";

    my $config = LANraragi::Model::Config->get_redis_config;
    my $key = 'LRR_RESTORE_CHECKPOINT';
    my %journal = $config->hgetall($key);
    my $id = $job->id;
    my $digest = sha256_hex($json_data);
    die "A newer backup restore superseded this job.\n" if ($journal{job} // 0) > $id;
    return if ($journal{job} // 0) == $id && $journal{complete};
    if (($journal{digest} // '') ne $digest || $journal{complete}) {
        %journal = (digest => $digest, job => $id, snapshot => join('-', $id, gettimeofday(), $$));
        $config->multi;
        $config->del($key);
        $config->hset($key, %journal);
        $config->exec;
    } else {
        $config->hset($key, job => $id);
    }

    my $snapshot = "$dir/before-$journal{snapshot}.json";
    unless (-f $snapshot) {
        my ($fh, $path) = tempfile('before-XXXXXX', DIR => $dir, UNLINK => 1);
        binmode $fh;
        print {$fh} build_backup_JSON() or die "Cannot write pre-restore backup: $!\n";
        close $fh or die "Cannot close pre-restore backup: $!\n";
        rename($path, $snapshot) or die "Cannot publish pre-restore backup: $!\n";
    }
    _apply_restore($json, $job, \%journal, sub { $config->hset($key, @_) });
    $config->hset($key, complete => 1);
    $config->quit;
}

sub _restore_archive_stamps {
    my ($redis, $archive, $ids, $records) = @_;
    my $script = <<'LUA';
local archive, ids, records = unpack(ARGV)
if redis.call('EXISTS', archive) == 0 or redis.call('SISMEMBER', 'LRR_DELETING', archive) == 1 then return 0 end
ids = cjson.decode(ids)
records = cjson.decode(records)
local restored, kept = {}, {}
for _, key in ipairs(ids) do
    local record = records[key]
    local owner = redis.call('HGET', key, 'archive_id')
    if not kept[key] and (owner == archive or (not owner and record and redis.call('EXISTS', key) == 0)) then
        if record then
            redis.call('HSET', key, 'archive_id', archive, 'content', record.content, 'position', record.position)
            if record.page ~= nil then redis.call('HSET', key, 'page', record.page) end
        end
        table.insert(restored, key)
        kept[key] = true
    end
end
local previous = redis.call('HGET', archive, 'stamps') or '[]'
local ok, old = pcall(cjson.decode, previous)
if ok and string.match(previous, '^%s*%[') then
    for _, key in ipairs(old) do
        if type(key) == 'string' and string.match(key, '^STAMPS_%d+_%d+$')
            and not kept[key] and redis.call('HGET', key, 'archive_id') == archive then
            redis.call('DEL', key)
        end
    end
end
redis.call('HSET', archive, 'stamps', #restored > 0 and cjson.encode(restored) or '[]')
return 1
LUA
    return evalsha_cached($redis, 'restore_archive_stamps', $script, $archive, encode_json($ids), encode_json($records));
}

# Synchronous model entry point retained for callers that own the lifecycle.
sub restore_from_JSON {
    my ($json_data, $job) = @_;
    return _apply_restore(_validate_restore_payload(decode_json($json_data)), $job, {}, sub {});
}

sub _apply_restore {
    my ($json, $job, $journal, $checkpoint) = @_;
    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger("Backup/Restore", "lanraragi");
    unless ($journal->{cleaned}) {
        LANraragi::Utils::Database::clean_database();
        $checkpoint->(cleaned => 1);
    }

    my ($tank_count, $cat_count, $arc_count) = @{$journal}{qw(tanks categories archives)};
    $_ //= 0 for ($tank_count, $cat_count, $arc_count);
    my $skipped = $journal->{skipped} // 0;
    my %stamp_records;
    for my $stamp (@{$json->{stamps}}) {
        $stamp_records{$stamp->{archive_id}}{$stamp->{stamp_id}} = $stamp;
    }
    my $report = sub {
        my ($status) = @_;
        return unless $job;
        $job->note(
            categories_processed => $cat_count, total_categories => scalar(@{$json->{categories}}),
            tankoubons_processed => $tank_count, total_tankoubons => scalar(@{$json->{tankoubons}}),
            archives_processed => $arc_count, total_archives => scalar(@{$json->{archives}}),
            skipped_memberships => $skipped, status => $status
        );
    };

    for my $i ($tank_count .. $#{$json->{tankoubons}}) {
        my $tank = $json->{tankoubons}[$i];
        my $id = $tank->{tankid};
        my ($locked) = exec_with_lock_pure(["tankoubon-write:$id"], sub {
            LANraragi::Model::Tankoubon::create_tankoubon($tank->{name}, $id) unless $redis->exists($id);
            my ($updated, $error) = LANraragi::Model::Tankoubon::update_metadata(
                $id, {metadata => {map {$_ => $tank->{$_} // ''} qw(name summary tags)}} );
            die "Could not restore Tankoubon $id: $error\n" unless $updated;
            my @archives = grep { $redis->exists($_) && !$redis->sismember('LRR_DELETING', $_) } @{$tank->{archives}};
            ($updated, $error) = LANraragi::Model::Tankoubon::update_archive_list($id, {archives => \@archives});
            die "Could not restore Tankoubon $id members: $error\n" unless $updated;
            $skipped += @{$tank->{archives}} - @archives;
        });
        die "Tankoubon $id is busy. Retry the restore.\n" unless $locked;
        $checkpoint->(tanks => ++$tank_count, skipped => $skipped);
        $report->("Restoring tankoubons...");
    }

    for my $i ($cat_count .. $#{$json->{categories}}) {
        my $category = $json->{categories}[$i];
        my $id = $category->{catid};
        my ($locked) = exec_with_lock_pure(["category-write:$id"], sub {
            $skipped += LANraragi::Model::Category::restore_category(
                $redis, $id, @{$category}{qw(name search pinned archives)});
        });
        die "Category $id is busy. Retry the restore.\n" unless $locked;
        $checkpoint->(categories => ++$cat_count, skipped => $skipped);
        $report->("Restoring categories...");
    }

    for my $i ($arc_count .. $#{$json->{archives}}) {
        my $archive = $json->{archives}[$i];
        my $id = $archive->{arcid};
        my ($locked) = exec_with_lock_pure(["archive-write:$id"], sub {
            return if !$redis->exists($id) || $redis->sismember('LRR_DELETING', $id);
            set_title($id, $archive->{title});
            set_tags($id, $archive->{tags});
            set_summary($id, $archive->{summary});

            my @fields = (toc => redis_encode($archive->{toc} // '{}'));
            push @fields, progress => $archive->{progress} if exists $archive->{progress};
            push @fields, spreadstart => $archive->{spreadstart} if defined $archive->{spreadstart};
            push @fields, thumbhash => redis_encode($archive->{thumbhash} // '')
                if length($redis->hget($id, 'thumbhash') // '');
            $redis->hset($id, @fields);
            _restore_archive_stamps($redis, $id, $archive->{stamp_ids}, $stamp_records{$id} // {});
        });
        die "Archive $id is busy. Retry the restore.\n" unless $locked;
        $checkpoint->(archives => ++$arc_count);
        $report->("Restoring archives...") if $arc_count % 100 == 0;
    }

    $logger->warn("Skipped $skipped missing collection members during restore.") if $skipped;
    $report->("Finalizing restore...");
    invalidate_cache();
    $redis->quit;
}

1;
