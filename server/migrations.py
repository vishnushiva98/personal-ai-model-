"""SQLite column adds for existing DBs (create_all does not ALTER)."""

from __future__ import annotations

from sqlalchemy import inspect, text
from sqlalchemy.engine import Engine


def migrate_sqlite_schema(engine: Engine) -> None:
    if not str(engine.url).startswith("sqlite"):
        return

    inspector = inspect(engine)

    with engine.begin() as conn:
        tables = inspector.get_table_names()

        if "settings" not in tables:
            conn.execute(
                text(
                    "CREATE TABLE settings ("
                    "key VARCHAR(255) NOT NULL PRIMARY KEY, "
                    "value TEXT NOT NULL)"
                )
            )

        if "system_settings" not in tables:
            conn.execute(
                text(
                    "CREATE TABLE system_settings ("
                    "id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "
                    "ai_name VARCHAR(255) NOT NULL, "
                    "ai_role VARCHAR(255) NOT NULL, "
                    "ai_domain VARCHAR(255) NOT NULL, "
                    "response_style VARCHAR(64) NOT NULL, "
                    "ai_character VARCHAR(255) NOT NULL DEFAULT 'No-nonsense/Direct', "
                    "strict_mode INTEGER NOT NULL DEFAULT 0, "
                    "expertise_level INTEGER NOT NULL DEFAULT 5, "
                    "temperature REAL NOT NULL)"
                )
            )

        if "system_settings" in tables:
            cols = {c["name"] for c in inspector.get_columns("system_settings")}
            if "ai_character" not in cols:
                conn.execute(
                    text(
                        "ALTER TABLE system_settings ADD COLUMN "
                        "ai_character VARCHAR(255) NOT NULL DEFAULT 'No-nonsense/Direct'"
                    )
                )
                conn.execute(
                    text(
                        "UPDATE system_settings SET ai_character = response_style"
                    )
                )
            if "strict_mode" not in cols:
                conn.execute(
                    text(
                        "ALTER TABLE system_settings ADD COLUMN "
                        "strict_mode INTEGER NOT NULL DEFAULT 0"
                    )
                )
            if "expertise_level" not in cols:
                conn.execute(
                    text(
                        "ALTER TABLE system_settings ADD COLUMN "
                        "expertise_level INTEGER NOT NULL DEFAULT 5"
                    )
                )

        if "system_settings" in inspect(engine).get_table_names():
            cols_lm = {
                c["name"]
                for c in inspect(engine).get_columns("system_settings")
            }
            if "last_used_mode" not in cols_lm:
                conn.execute(
                    text(
                        "ALTER TABLE system_settings ADD COLUMN "
                        "last_used_mode VARCHAR(32) NOT NULL DEFAULT 'ultimate'"
                    )
                )

        if "messages" in tables:
            cols = {c["name"] for c in inspector.get_columns("messages")}
            if "timestamp" not in cols:
                conn.execute(
                    text("ALTER TABLE messages ADD COLUMN timestamp DATETIME")
                )
            if "attachment_path" not in cols:
                conn.execute(
                    text("ALTER TABLE messages ADD COLUMN attachment_path VARCHAR(1024)")
                )
            cols = {c["name"] for c in inspector.get_columns("messages")}
            if "used_mode" not in cols:
                conn.execute(
                    text("ALTER TABLE messages ADD COLUMN used_mode VARCHAR(32)")
                )
            if "generation_duration" not in cols:
                conn.execute(
                    text("ALTER TABLE messages ADD COLUMN generation_duration REAL")
                )

        # Legacy: old DB used chat_sessions table name
        if "chat_sessions" in tables and "sessions" not in tables:
            cols = {c["name"] for c in inspector.get_columns("chat_sessions")}
            if "folder_id" not in cols:
                conn.execute(
                    text("ALTER TABLE chat_sessions ADD COLUMN folder_id INTEGER")
                )

        if "custom_options" not in tables:
            conn.execute(
                text(
                    "CREATE TABLE custom_options ("
                    "id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "
                    "option_type VARCHAR(32) NOT NULL, "
                    "value TEXT NOT NULL, "
                    "created_at DATETIME NOT NULL, "
                    "CONSTRAINT uq_custom_options_type_value "
                    "UNIQUE (option_type, value)"
                    ")"
                )
            )
            conn.execute(
                text(
                    "CREATE INDEX ix_custom_options_option_type "
                    "ON custom_options (option_type)"
                )
            )

        # Legacy "Unfiled" folder (id=1 + name): detach chats and delete row only for that seed.
        if "folders" in tables and "sessions" in tables:
            row = conn.execute(
                text(
                    "SELECT id FROM folders WHERE id = 1 "
                    "AND LOWER(TRIM(name)) IN ('unfiled', 'un-filed')"
                )
            ).fetchone()
            if row is not None:
                conn.execute(
                    text("UPDATE sessions SET folder_id = NULL WHERE folder_id = 1")
                )
                conn.execute(
                    text("DELETE FROM folders WHERE id = 1")
                )
