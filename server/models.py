from __future__ import annotations

import enum
from datetime import datetime

from sqlalchemy import (
    Boolean,
    DateTime,
    Float,
    ForeignKey,
    Integer,
    String,
    Text,
    UniqueConstraint,
)
from sqlalchemy.orm import Mapped, mapped_column, relationship

from database import Base


class ThinkingMode(str, enum.Enum):
    """Canonical thinking/chat modes; stored lowercase in DB (``last_used_mode``, ``used_mode``)."""

    FLASH = "flash"
    BRAIN = "brain"
    ULTIMATE = "ultimate"
    ARTIST = "artist"


class Folder(Base):
    """Folders: id, name."""

    __tablename__ = "folders"

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    name: Mapped[str] = mapped_column(String(255), nullable=False)

    sessions: Mapped[list[ChatSession]] = relationship(back_populates="folder")


class ChatSession(Base):
    """Sessions: id, title, folder_id."""

    __tablename__ = "sessions"

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    title: Mapped[str] = mapped_column(String(255), nullable=False, default="New chat")
    created_at: Mapped[datetime] = mapped_column(
        DateTime,
        nullable=False,
        default=datetime.utcnow,
    )
    folder_id: Mapped[int | None] = mapped_column(
        Integer,
        ForeignKey("folders.id", ondelete="SET NULL"),
        nullable=True,
        index=True,
    )

    folder: Mapped[Folder | None] = relationship(back_populates="sessions")
    messages: Mapped[list[Message]] = relationship(
        back_populates="session",
        cascade="all, delete-orphan",
    )


class Setting(Base):
    """Key/value app settings (e.g. system prompt for Ollama)."""

    __tablename__ = "settings"

    key: Mapped[str] = mapped_column(String(255), primary_key=True)
    value: Mapped[str] = mapped_column(Text, nullable=False)


class SystemSettings(Base):
    """Singleton AI persona: use row id=1 (enforced in application logic)."""

    __tablename__ = "system_settings"

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    ai_name: Mapped[str] = mapped_column(String(255), nullable=False, default="Jarvis")
    ai_role: Mapped[str] = mapped_column(
        String(255),
        nullable=False,
        default="Full-Stack Engineer",
    )
    ai_domain: Mapped[str] = mapped_column(
        String(255),
        nullable=False,
        default="Flutter/FastAPI",
    )
    # Legacy column; kept in sync with ai_character (truncated) for older code paths.
    response_style: Mapped[str] = mapped_column(
        String(64),
        nullable=False,
        default="No-nonsense/Direct",
    )
    ai_character: Mapped[str] = mapped_column(
        String(255),
        nullable=False,
        default="No-nonsense/Direct",
    )
    strict_mode: Mapped[bool] = mapped_column(
        Boolean,
        nullable=False,
        default=False,
    )
    expertise_level: Mapped[int] = mapped_column(
        Integer,
        nullable=False,
        default=5,
    )
    temperature: Mapped[float] = mapped_column(
        Float,
        nullable=False,
        default=0.7,
    )
    # flash | brain | ultimate | artist — persisted for next app launch (see [ThinkingMode]).
    last_used_mode: Mapped[str] = mapped_column(
        String(32),
        nullable=False,
        default="ultimate",
    )


class CustomOption(Base):
    """User-saved dropdown values (role, domain, character, system prompt body)."""

    __tablename__ = "custom_options"
    __table_args__ = (
        UniqueConstraint(
            "option_type",
            "value",
            name="uq_custom_options_type_value",
        ),
    )

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    option_type: Mapped[str] = mapped_column(String(32), nullable=False, index=True)
    value: Mapped[str] = mapped_column(Text, nullable=False)
    created_at: Mapped[datetime] = mapped_column(
        DateTime,
        nullable=False,
        default=datetime.utcnow,
    )


class Message(Base):
    """Messages: id, session_id, role, content, timestamp."""

    __tablename__ = "messages"

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    session_id: Mapped[int] = mapped_column(
        Integer,
        ForeignKey("sessions.id", ondelete="CASCADE"),
        nullable=False,
        index=True,
    )
    role: Mapped[str] = mapped_column(String(32), nullable=False)
    content: Mapped[str] = mapped_column(Text, nullable=False)
    # Server-side basename under UPLOAD_DIR (any extension); exposed as file_path in API too.
    attachment_path: Mapped[str | None] = mapped_column(String(1024), nullable=True)
    timestamp: Mapped[datetime] = mapped_column(
        DateTime,
        nullable=False,
        default=datetime.utcnow,
    )
    # Filled on assistant rows: thinking mode ([ThinkingMode]) + generation time (seconds).
    used_mode: Mapped[str | None] = mapped_column(String(32), nullable=True)
    generation_duration: Mapped[float | None] = mapped_column(
        Float,
        nullable=True,
    )

    session: Mapped[ChatSession] = relationship(back_populates="messages")
