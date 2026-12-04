#!/usr/bin/env python3
"""Register through both disposable servers and read each other's sessions."""
import argparse
import json
from datetime import datetime, timezone
from http.client import HTTPConnection
from http.cookies import SimpleCookie
from secrets import token_hex
from urllib.parse import parse_qs, urlsplit
from uuid import uuid4

from pymongo import MongoClient

AUTH = "/api/v1/auth/"
PROFILE = "/api/v1/users/me"


def request(port, method, path, *, body=None, headers=None):
    supplied = dict(headers or {})
    if body is not None:
        supplied["Content-Type"] = "application/json"
    connection = HTTPConnection("127.0.0.1", port, timeout=20)
    try:
        connection.request(method, path, json.dumps(body) if body is not None else None, supplied)
        response = connection.getresponse()
        raw = response.read(65536)
        if response.status != 200:
            raise RuntimeError(f"{method} {path} on {port} returned HTTP {response.status}")
        return json.loads(raw), response.headers.get_all("Set-Cookie") or []
    finally:
        connection.close()


def session_cookie(headers):
    active = []
    for header in headers:
        cookie = SimpleCookie()
        cookie.load(header)
        if (session := cookie.get("nyx_session")) and session.value and session["max-age"] != "0":
            assert session["httponly"], "session cookie lacked HttpOnly"
            active.append("nyx_session=" + session.coded_value)
    assert len(active) == 1, "expected one active legacy-mode session cookie"
    return {"Cookie": active[0]}


def assert_profile(port, user_id, headers):
    response, _ = request(port, "GET", PROFILE, headers=headers)
    assert response["id"] == user_id, "mismatched authenticated account"


def exercise(db, writer, reader):
    invite_id = str(uuid4())
    invite = "NYXID-" + token_hex(8).upper()
    now = datetime.now(timezone.utc)
    db.invite_codes.insert_one({
        "_id": invite_id, "code": invite, "max_uses": 1, "used_count": 0,
        "created_by": str(uuid4()), "note": None, "is_active": True,
        "created_at": now, "updated_at": now, "usages": [], "reservations": [],
    })
    login = {"email": f"qa-{token_hex(8)}@example.test", "password": "QA!" + token_hex(20)}
    account, _ = request(writer, "POST", AUTH + "register", body={
        **login, "display_name": "Compatibility QA", "invite_code": invite,
    })
    user_id = account["user_id"]
    persisted = db.invite_codes.find_one({"_id": invite_id})
    assert persisted["used_count"] == 1 and not persisted.get("reservations")
    assert [row["user_id"] for row in persisted["usages"]] == [user_id]
    assert db.users.count_documents({"_id": user_id, "email": login["email"]}) == 1

    _, cookies = request(writer, "POST", AUTH + "login", body={**login, "client": "web"})
    assert_profile(reader, user_id, session_cookie(cookies))
    tokens, _ = request(writer, "POST", AUTH + "login", body={**login, "client": "mobile"})
    assert_profile(reader, user_id, {"Authorization": "Bearer " + tokens["access_token"]})
    rotated, _ = request(reader, "POST", AUTH + "refresh", body={"refresh_token": tokens["refresh_token"]})
    assert rotated["refresh_token"] != tokens["refresh_token"], "refresh token did not rotate"
    assert_profile(writer, user_id, {"Authorization": "Bearer " + rotated["access_token"]})
    assert db.sessions.count_documents({"user_id": user_id}) == 2, "unexpected session count"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference_port", type=int)
    parser.add_argument("candidate_port", type=int)
    parser.add_argument("mongo_uri", help="credential-free loopback URI with database acceptance_mixed")
    args = parser.parse_args()
    uri = urlsplit(args.mongo_uri)
    options = parse_qs(uri.query)
    if not (uri.scheme == "mongodb" and uri.port and uri.netloc == f"127.0.0.1:{uri.port}"
            and uri.path == "/acceptance_mixed" and not uri.fragment
            and set(options) == {"replicaSet", "directConnection"}
            and len(options["replicaSet"]) == 1 and options["directConnection"] == ["true"]):
        parser.error("use a dedicated 127.0.0.1 replica set and the database acceptance_mixed")
    if not all(1024 <= port <= 65535 for port in (args.reference_port, args.candidate_port)):
        parser.error("use two unprivileged loopback server ports")
    if args.reference_port == args.candidate_port:
        parser.error("use different server ports")
    with MongoClient(args.mongo_uri, serverSelectionTimeoutMS=3000) as mongo:
        db = mongo.get_default_database()
        for name, first, second in [
            ("reference to candidate", args.reference_port, args.candidate_port),
            ("candidate to reference", args.candidate_port, args.reference_port),
        ]:
            exercise(db, first, second)
            print(f"{name}: invite, browser session, bearer session and refresh passed")


if __name__ == "__main__":
    main()
