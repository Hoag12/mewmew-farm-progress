CREATE TABLE IF NOT EXISTS progress (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  body TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  win_started_at INTEGER NOT NULL,
  win_started_placed INTEGER NOT NULL
);
