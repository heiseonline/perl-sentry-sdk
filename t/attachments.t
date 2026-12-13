use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Scopes qw(fresh_scopes);
use File::Temp ();
use Sentry::Attachment;
use Sentry::Internal::DataCategory ();
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Transport::Memory;

my $transport;

sub init(%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $transport, %options });
  return;
}

# Type, headers and payload of the items of each envelope
sub sent() {
  return [
    map {
      [
        map {
          [$_->type, $_->headers, ref $_->payload ? '(event)' : $_->payload]
        } $_->items->@*,
      ]
    } $transport->envelopes->@*,
  ];
}

sub temp_file($content) {
  my $file = File::Temp->new(SUFFIX => '.log');
  print {$file} $content;
  close $file;
  return $file;
}

describe 'Attachments' => sub {
  before each => sub {
    fresh_scopes();
    init();
  };

  it 'are sent with errors and messages of the scope, read when sent' => sub {
    my $file = temp_file("old\n");
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_attachment({ path => "$file" });
      $scope->add_attachment({
        bytes => "\x{263a}",
        filename => 'smile.txt',
        attachment_type => 'event.attachment',
      });
      open my $handle, '>', "$file" or die $!;
      print {$handle} "new\n";
      close $handle;
      Sentry::SDK->capture_message('with attachments');
    });
    Sentry::SDK->capture_message('without');

    my $name = ($file =~ m{([^/]+)\z})[0];
    is_deeply sent, [
      [
        [event => {}, '(event)'],
        [
          attachment => { filename => $name, content_type => 'text/plain' },
          "new\n",
        ],
        [
          attachment => {
            filename => 'smile.txt',
            content_type => 'text/plain',
            attachment_type => 'event.attachment',
          },
          "\xe2\x98\xba",
        ],
      ],
      [[event => {}, '(event)']],
    ];
  };

  # Spec: telemetry/attachments/#wire-standard-attachment
  it 'are sent with a file name without path' => sub {
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_attachment({
        bytes => 'a',
        filename => '/tmp/reports/a.csv',
      });
      $scope->add_attachment({ bytes => 'b', filename => 'C:\\Temp\\b.txt' });
      $scope->add_attachment({ bytes => 'c', filename => '/' });
      Sentry::SDK->capture_message('with attachments');
    });

    is_deeply [map { $_->[1]{filename} } sent->[0]->@[1 .. 3]],
      ['a.csv', 'b.txt', '/'];
  };

  it 'are not sent with spans' => sub {
    init(traces_sample_rate => 1);
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->add_attachment({ bytes => 'x', filename => 'x.bin' });
    });
    Sentry::SDK->start_span({ name => 'job' })->end;

    is_deeply sent, [
      [
        [
          span => {
            content_type => 'application/vnd.sentry.items.span.v2+json',
            item_count => 1,
          },
          '(event)',
        ],
      ],
    ];
  };

  it 'are in the hint of before_send, which may change them' => sub {
    my @seen;
    init(before_send => sub ($event, $hint) {
      @seen = map { $_->filename } $hint->{attachments}->@*;
      $hint->{attachments} = [
        Sentry::Attachment->new(bytes => sub { 'lazy' }, filename => 'b'),
        { bytes => 'hash', filename => 'c' },
      ];
      return $event;
    });
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->add_attachment({ bytes => 'a', filename => 'a' });
    });
    Sentry::SDK->capture_message('changed');

    is_deeply [\@seen, sent],
      [
        ['a'],
        [
          [
            [event => {}, '(event)'],
            [attachment => { filename => 'b' }, 'lazy'],
            [attachment => { filename => 'c' }, 'hash'],
          ],
        ],
      ];
  };

  it 'are left out if unreadable or too large, the event is sent' => sub {
    init(max_attachment_size => 3);
    my $big = temp_file('abcd');
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope
        ->add_attachment({ path => '/nonexistent/file.txt' })
        ->add_attachment({ path => "$big", filename => 'big.log' })
        ->add_attachment({ bytes => 'abcd', filename => 'big.bin' })
        ->add_attachment({ bytes => 'abc', filename => 'fits.bin' });
    });
    my $stderr = stderr_of { Sentry::SDK->capture_message('partly') };

    is_deeply [sent, [split /\n/, $stderr]],
      [
        [
          [
            [event => {}, '(event)'],
            [attachment => { filename => 'fits.bin' }, 'abc'],
          ],
        ],
        [
          '[Sentry] WARNING: Not attaching file.txt: reading it failed: ' .
            'No such file or directory',
          '[Sentry] WARNING: Not attaching big.log: 4 bytes, more than 3',
          '[Sentry] WARNING: Not attaching big.bin: 4 bytes, more than 3',
        ],
      ];
  };

  it 'are removed by clear_attachments and clear' => sub {
    my $scope = Sentry::Scope->new;
    $scope->add_attachment({ bytes => 'a', filename => 'a' });
    my $clone = $scope->clone;
    $scope->clear_attachments;
    $clone->clear;

    is_deeply [$scope->attachments, $clone->attachments], [[], []];
  };

  it 'die on wrong arguments where they are added' => sub {
    my @errors = map {
      my $args = $_;
      eval {
        Sentry::Scope->new->add_attachment($args);
        1;
      }
        ? ''
        : $@ =~ s/ at .*//sr;
    } {},
      { bytes => 'x' },
      { path => 'a', colour => 'red' },
      { bytes => [], filename => 'x' },
      '/etc/hosts';

    is_deeply \@errors, [
      'Sentry::Attachment: path or bytes required',
      'Sentry::Attachment: filename required for bytes',
      'Sentry::Attachment: unknown arguments colour',
      'Sentry::Attachment: bytes must be a string or a code reference',
      'Sentry::Attachment: not an attachment or a hash of its arguments: ' .
        '/etc/hosts',
    ];
  };

  it 'count their bytes in client reports' => sub {
    my $item = Sentry::Attachment->new(
      bytes => 'abcd',
      filename => 'a',
    )->to_envelope_item(10);
    my $empty = Sentry::Attachment->new(
      bytes => '',
      filename => 'a',
    )->to_envelope_item(10);

    is_deeply [[$item->quantities], [$empty->quantities]],
      [
        [[Sentry::Internal::DataCategory::ATTACHMENT, 4]],
        [[Sentry::Internal::DataCategory::ATTACHMENT, 1]],
      ];
  };
};

runtests;
