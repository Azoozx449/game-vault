// node restore.mjs backup.json > restore.sql
// Turns a full backup into one SQL file for a project where the schema files were already run.
// Accounts keep their ids and password hashes, so everyone signs in with the same password.
import { readFileSync } from 'node:fs';
const { db } = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const q = v => { let t = '$gv$'; while (JSON.stringify(v).includes(t)) t = '$gv' + Math.random().toString(36).slice(2, 6) + '$'; return t + JSON.stringify(v) + t; };
const ins = (tbl, rows, skip = []) => {
  if (!rows?.length) return '';
  const cols = Object.keys(rows[0]).filter(c => !skip.includes(c)).map(c => `"${c}"`).join(',');
  return `insert into ${tbl} (${cols}) overriding system value select ${cols} from jsonb_populate_recordset(null::${tbl}, ${q(rows)}::jsonb) on conflict do nothing;\n`;
};
const T = ['games', 'libraries', 'profiles', 'friends', 'mods', 'reviews', 'game_tags', 'shared_cols', 'shared_members', 'shared_items', 'lib_shares', 'col_looks', 'links', 'col_no', 'game_lists', 'game_players', 'theme_votes', 'theme_use', 'invites', 'theme_pubs', 'theme_ask', 'usage_days', 'designs', 'polls', 'poll_votes', 'ideas', 'idea_votes', 'idea_bans', 'idea_notes', 'play_names', 'app_config'];
process.stdout.write('begin;\nset local session_replication_role = replica; -- no triggers or foreign key order while loading\n'
  + ins('auth.users', db.auth_users, ['confirmed_at']) + ins('auth.identities', db.auth_identities, ['email'])
  + T.map(t => ins('public.' + t, db[t])).join('') + 'commit;\n');
