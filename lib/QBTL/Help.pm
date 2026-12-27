package QBTL::Help;

use v5.40;
use common::sense;
use feature qw( signatures );

sub topic ( $class, $name ) {
  my %topics = $class->topics;
  return $topics{$name} // $topics{main};
}

sub all ( $class ) {
  my %topics = $class->topics;

  return [ @topics{qw( main local meta qbt search queue )} ];
}

sub topics ( $class ) {
  return (
    main => {
             title    => 'QBTL',
             usage    => 'qbtl <command> [options]',
             commands => [
                     [ help => 'Show this help; use help all for every topic' ],
                     [ init => 'initialize/update the QBTL database' ],
                     [ queue => 'Manage plans and execute ADD tasks or batches' ],
                     [ audit => "Reconcile the deletion and restoration queues" ],
                     [ local   => 'local scan and summary commands' ],
                     [ meta    => 'hash-centered metadata commands' ],
                     [ qbt     => 'qBittorrent API commands' ],
                     [ search  => 'search qBT data' ],
                     [ setup   => 'create/update the QBTL database' ],
                     [ version => 'Show QBTL version' ],
             ],
    },

    queue => {
      title => 'QBTL execution queue',
      usage => 'qbtl queue [list | plan list | plan show ID | CATEGORY list|batch ID|task ID|check ID|cancel ID]',
      commands => [
        [ list => 'List all planned relocation batches' ],
        [ 'volume_offline list | NAME [batch ID]' => 'Inspect volume holds. Execution disabled.' ],
        [ 'plan list | plan show ID' => 'Review global plans' ],
        [ 'duplicates batch ID' => 'Move remaining verified duplicates in one batch' ],
        [ 'duplicates direct review' => 'Create a read-only duplicate report and SQLite snapshot' ],
        [ 'duplicates direct batch ID DIR --dry-run' => 'Recheck a reviewed batch without relocation' ],
        [ 'duplicates task ID' => 'Move one verified duplicate to queued_for_deletion' ],
        [ 'duplicates batch|task ID --dry-run [--verbose]' => 'Revalidate duplicates without moving files or updating the queue' ],
        [ 'CATEGORY' => 'duplicates, problems, restoration or consolidate. Only duplicates can move.' ],
        [ 'add task ID' => 'Submit one eligible task and verify metadata' ],
        [ 'add task ID --dry-run' => 'Preview one ADD without changing the queue' ],
        [ 'add batch ID' => 'Submit eligible unattempted tasks in one batch' ],
        [ 'add batch ID --dry-run' => 'Preview an ADD batch without submission' ],
        [ 'add batch' => 'list | create TASK_ID ... | show ID | check ID | cancel ID' ],
        [ add => 'ADD tasks only: list | show ID | check ID | cancel ID | from-batch ID (queue only)' ],
        [ show => 'Show batch totals, add --verbose to see paths' ],
        [ check => 'Check sources, keepers, destinations and space' ],
        [ cancel => 'Cancel outstanding work without moving files' ],
      ],
    },
    local => {
           title    => 'QBTL local commands',
           usage    => 'qbtl local scan|refresh [PATH] [--cached] [--dry-run] [--verbose] [--duplicates|--problems|--restoration|--consolidate]',
           commands => [
                    [ help    => 'Show this help' ],
                    [ summary => 'Show local torrent file scan summary' ],
                    [ scan    => 'Full local .torrent/.fastresume scan' ],
                    [ 'backup-duplicate NAME.torrent KEEPER.torrent --dry-run|--move'
                      => 'Verify one unusual BT_backup file against an external copy and optionally queue it for deletion' ],
                    [ 'reconcile --dry-run|--apply' => 'Review or prune confirmed absent local inventory paths only' ],
                    [ refresh => 'Refresh identities and plan changed files' ],
           ],
           examples => [
                         'qbtl local summary',
                         'qbtl local scan',
                         'qbtl local refresh',
                         'qbtl local refresh /path/to/directory',
                         'qbtl local scan /path/to/file.torrent',
                         'qbtl local scan /path/to/directory',
           ],
    },

    meta => {
       title    => 'QBTL metadata commands',
       usage    => 'qbtl meta <command>',
       commands => [
         [
           candidates => 'list observed keys that are candidates for promotion'
         ],
         [
           keys => 'list observed metadata keys; use keys all for key inventory'
         ],
         [ key      => 'inspect one observed metadata key' ],
         [ promote  => 'promote an observed metadata key to a real column' ],
         [ promoted => 'list promoted metadata keys' ],
         [ set      => 'set a manual hash-tied value' ],
         [ get      => 'show manual values for a hash' ],
         [ unset    => 'remove a manual hash-tied value' ],
       ],
       examples => [
                     'qbtl meta keys',
                     'qbtl meta keys all',
                     'qbtl meta key qBt-savePath',
                     'qbtl meta set <hash> preferred_path /Volumes/Media',
                     'qbtl meta get <hash>',
                     'qbtl meta promote qBt-savePath',
                     'qbtl meta promoted',
                     'qbtl meta unset <hash> preferred_path',
       ],
    },

    qbt => {
            title    => 'QBT qBittorrent commands',
            usage    => 'qbtl qbt <command>',
            commands => [
                    [ add  => 'Queue a new torrent or metadata repair by scanned path or hash (queue only)' ],
                    [ help => 'Show this help' ],
                    [ info            => 'Fetch qBittorrent torrents/info' ],
                    [ preferences => 'Store/list qBittorrent app/preferences' ],
                    [ refresh     => 'Store qBittorrent torrents/info rows' ],
                    [ version     => 'Show qBittorrent version' ],
            ],
            examples => [
                          'qbtl qbt help',
                          'qbtl qbt add /path/to/file.torrent',
                          'qbtl qbt add <hash>',
                          'qbtl qbt info',
                          'qbtl qbt preferences',
                          'qbtl qbt preferences keys',
                          'qbtl qbt refresh',
                          'qbtl qbt version',
            ],
    },

    search => {
               title    => 'QBTL search commands',
               usage    => 'qbtl search <field> <value>',
               commands => [
                             [ help => 'Show this help' ],
                             [ hat  => 'hash as name' ],
                             [ list => 'List searchable qBT fields' ],
               ],
               examples => [
                             'qbtl search hat',
                             'qbtl search list',
                             'qbtl search name ubuntu',
                             'qbtl search total_size "> 10 G"',
               ],
    }, );
}

1;
