-- Preserve local operation history independently of qBittorrent JSON updates.
ALTER TABLE API_torrents_info_index ADD COLUMN qbt_last TEXT;
