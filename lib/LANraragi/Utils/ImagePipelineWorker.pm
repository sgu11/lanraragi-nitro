package LANraragi::Utils::ImagePipelineWorker;

use v5.36;
use strict;
use warnings;
use Storable qw(nstore retrieve);
use LANraragi::Model::Archive;
use LANraragi::Model::Reader;

# Invoked only by the local image pipeline with owner-created 0600 files.
sub run ($request, $output) {
    my $job = retrieve($request);
    my $result = eval {
        ($job->{operation} // '') eq 'thumbnail'
            ? LANraragi::Utils::Archive::_extract_thumbnail(@{$job->{args}})
            : LANraragi::Model::Archive::compute_page($job);
    };
    my $error = $@;
    nstore($error ? {error => "$error"} : {result => $result}, $output);
}

1;
