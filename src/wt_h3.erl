%% Copyright (c) 2026, Benoit Chesneau.
%% Licensed under the Apache License, Version 2.0.
%%
%% @doc HTTP/3 WebTransport protocol helpers.
%%
%% This module bridges the generic HTTP/3 connection layer from quic_h3
%% with WebTransport-specific session negotiation and capsule handling.
%%
-module(wt_h3).

-export([default_settings/0, default_settings/1]).
-export([server_settings/2, client_settings/2, peer_setting/2]).
-export([request_headers/2, request_headers/3, request_headers/4]).
-export([request_session/4, request_session/5]).
-export([response_status/1, is_success_response/1]).
-export([validate_wt_support/2, validate_wt_support/3]).
-export([validate_client/2, select_draft/1, legacy_draft/2]).
-export([detect_compat_mode/1]).
-export([send_capsule/3, close_session/4, drain_session/2]).

-include("webtransport.hrl").

%% SETTINGS_H3_DATAGRAM (RFC 9297 §2.1.1).
-define(H3_SETTING_DATAGRAM, 16#33).

-type headers() :: [{binary(), binary()}].
-type compat_mode() :: latest | legacy_browser_compat.
%% What a client speaks: `legacy_browser_compat' is draft-02, `draft07' is
%% http3-07.
-type client_mode() :: compat_mode() | draft07.

-export_type([headers/0, compat_mode/0, client_mode/0]).

%% ============================================================================
%% Settings
%% ============================================================================

%% @deprecated Use `default_settings/1' with an explicit `compat_mode'.
%% Retained for the eunit suite and external callers that haven't migrated.
%% Returns the latest-spec settings.
-spec default_settings() -> map().
default_settings() ->
    default_settings(latest).

%% @doc Return default server H3 settings for the given compatibility mode.
-spec default_settings(compat_mode()) -> map().
default_settings(Mode) ->
    server_settings(Mode, #{}).

%% @doc H3 SETTINGS a WebTransport server advertises.
%%
%% `latest' advertises SETTINGS_WT_ENABLED under both the http3-17 and the
%% http3-15 codepoints: the two drafts share a wire format and the client's
%% own SETTINGS select the version (http3-17 §7.1). Keys are the integer
%% codepoints so the result does not depend on which value quic maps the
%% `wt_enabled' atom to. h3_datagram (0x33) is emitted by quic_h3 when
%% `h3_datagram_enabled => true'; it is not repeated here, since a duplicate
%% id is an H3_SETTINGS_ERROR (RFC 9114 §7.2.4.1).
%%
%% `Opts' may carry `max_data', `max_streams_bidi' and `max_streams_uni',
%% the initial limits we grant the peer.
-spec server_settings(compat_mode(), map()) -> map().
server_settings(latest, Opts) ->
    (flow_control_settings(Opts))#{
        enable_connect_protocol      => 1,
        ?SETTINGS_WT_ENABLED_H3      => 1,
        ?SETTINGS_WT_ENABLED_H3_D15  => 1
    };
server_settings(legacy_browser_compat, _Opts) ->
    %% draft-02 (Chrome / Firefox / quic-go v0.9) and http3-07 (Safari 26).
    %% Both use `:protocol webtransport' and the same wire format; the
    %% client's SETTINGS and draft-02 header tell them apart. We accept one
    %% http3-07 session per connection, as these sessions have no
    %% WebTransport flow control.
    #{
        enable_connect_protocol              => 1,
        ?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02 => 1,
        ?SETTINGS_WT_MAX_SESSIONS_D07         => 1
    }.

%% @doc H3 SETTINGS a WebTransport client sends.
%%
%% http3-17 §7.1: while the spec is a draft, a client sends
%% SETTINGS_WT_ENABLED for the draft version it speaks, so the server can
%% pick it. We speak http3-17 only. The initial flow-control limits declare
%% that we use flow control (http3-17 §5.1).
-spec client_settings(client_mode(), map()) -> map().
client_settings(latest, Opts) ->
    %% http3-17 §3.1 does not ask a client for enable_connect_protocol, and
    %% quic (3.4 and later) checks the server's before sending extended
    %% CONNECT. Sending it is allowed and has no effect on a server.
    (flow_control_settings(Opts))#{
        enable_connect_protocol => 1,
        ?SETTINGS_WT_ENABLED_H3 => 1
    };
client_settings(legacy_browser_compat, _Opts) ->
    #{enable_connect_protocol => 1, ?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02 => 1};
client_settings(draft07, _Opts) ->
    %% http3-07 §3.1: the value only has to be above 0 for a client.
    #{enable_connect_protocol => 1, ?SETTINGS_WT_MAX_SESSIONS_D07 => 1}.

flow_control_settings(Opts) ->
    #{
        wt_initial_max_data         => maps:get(max_data, Opts, ?DEFAULT_MAX_DATA),
        wt_initial_max_streams_bidi => maps:get(max_streams_bidi, Opts,
                                                ?DEFAULT_MAX_STREAMS_BIDI),
        wt_initial_max_streams_uni  => maps:get(max_streams_uni, Opts,
                                                ?DEFAULT_MAX_STREAMS_UNI)
    }.

%% @doc Look up a setting in a peer SETTINGS map by its codepoint.
%%
%% quic surfaces settings it knows as atoms and the rest as integer ids, and
%% which WebTransport codepoints it knows depends on its release. This finds
%% the value either way.
-spec peer_setting(map(), non_neg_integer()) -> non_neg_integer() | undefined.
peer_setting(Settings, Id) ->
    case maps:find(Id, Settings) of
        {ok, V} -> V;
        error -> peer_setting_by_atom(Settings, Id)
    end.

peer_setting_by_atom(Settings, Id) ->
    Matches = [V || {K, V} <- maps:to_list(Settings),
                    is_atom(K), setting_id(K) =:= Id],
    case Matches of
        [V | _] -> V;
        [] -> undefined
    end.

%% Codepoint of a quic setting atom.
setting_id(Key) ->
    quic_h3_frame:setting_to_id(Key).

%% ============================================================================
%% Session Establishment
%% ============================================================================

%% @doc Build WebTransport CONNECT request headers for the latest draft.
-spec request_headers(binary(), binary()) -> headers().
request_headers(Authority, Path) ->
    request_headers(Authority, Path, [], latest).

%% @doc Build WebTransport CONNECT request headers with additional custom headers.
-spec request_headers(binary(), binary(), headers()) -> headers().
request_headers(Authority, Path, ExtraHeaders) ->
    request_headers(Authority, Path, ExtraHeaders, latest).

%% @doc Build WebTransport CONNECT request headers for the specified compat mode.
-spec request_headers(binary(), binary(), headers(), client_mode()) -> headers().
request_headers(Authority, Path, ExtraHeaders, latest) ->
    %% draft-15 §3.2: `:protocol' MUST be `webtransport-h3'. No draft-02
    %% Sec- header on this path.
    BaseHeaders = [
        {<<":method">>, <<"CONNECT">>},
        {<<":protocol">>, <<"webtransport-h3">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, Authority},
        {<<":path">>, Path}
    ],
    BaseHeaders ++ strip_reserved_headers(ExtraHeaders);
request_headers(Authority, Path, ExtraHeaders, legacy_browser_compat) ->
    %% draft-02: `:protocol' = webtransport + the draft-02 marker header.
    %% Chrome / Firefox / quic-go v0.9 expect this exact shape.
    BaseHeaders = [
        {<<":method">>, <<"CONNECT">>},
        {<<":protocol">>, <<"webtransport">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, Authority},
        {<<":path">>, Path},
        {<<"sec-webtransport-http3-draft02">>, <<"1">>}
    ],
    BaseHeaders ++ strip_reserved_headers(ExtraHeaders);
request_headers(Authority, Path, ExtraHeaders, draft07) ->
    %% http3-07: `:protocol' = webtransport, no draft-02 header.
    BaseHeaders = [
        {<<":method">>, <<"CONNECT">>},
        {<<":protocol">>, <<"webtransport">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, Authority},
        {<<":path">>, Path}
    ],
    BaseHeaders ++ strip_reserved_headers(ExtraHeaders).

%% @doc Send a WebTransport CONNECT request on the H3 connection, returning the stream ID.
-spec request_session(pid(), binary(), binary(), headers()) ->
    {ok, non_neg_integer()} | {error, term()}.
request_session(H3Conn, Authority, Path, ExtraHeaders) ->
    request_session(H3Conn, Authority, Path, ExtraHeaders, latest).

%% @doc Send a WebTransport CONNECT request using the given compat mode.
-spec request_session(pid(), binary(), binary(), headers(), client_mode()) ->
    {ok, non_neg_integer()} | {error, term()}.
request_session(H3Conn, Authority, Path, ExtraHeaders, CompatMode) ->
    Headers = request_headers(Authority, Path, ExtraHeaders, CompatMode),
    quic_h3:request(H3Conn, Headers, #{end_stream => false}).

%% @doc Extract the numeric HTTP status code from response headers.
-spec response_status(headers()) -> {ok, non_neg_integer()} | {error, term()}.
response_status(Headers) ->
    case lists:keyfind(<<":status">>, 1, Headers) of
        {_, StatusBin} when is_binary(StatusBin) ->
            try
                {ok, binary_to_integer(StatusBin)}
            catch
                error:badarg -> {error, {invalid_status, StatusBin}}
            end;
        false ->
            {error, missing_status}
    end.

%% @doc Return true if the response headers contain a 2xx status code.
-spec is_success_response(headers()) -> boolean().
is_success_response(Headers) ->
    case response_status(Headers) of
        {ok, Status} when Status >= 200, Status < 300 -> true;
        _ -> false
    end.

%% ============================================================================
%% Peer Validation
%% ============================================================================

%% @doc Check that the peer advertises WebTransport support (latest draft).
-spec validate_wt_support(pid(), pid()) -> ok | {error, term()}.
validate_wt_support(H3Conn, QuicConn) ->
    validate_wt_support(H3Conn, QuicConn, latest).

%% @doc Check, on the client, that the server meets http3-17 §3.1: it
%% advertises SETTINGS_WT_ENABLED = 1 for our draft, extended CONNECT and
%% HTTP/3 datagrams, and its transport parameters enable QUIC datagrams and
%% RESET_STREAM_AT. Draft-02 servers (legacy mode) predate RESET_STREAM_AT
%% and are not held to it.
-spec validate_wt_support(pid(), pid(), client_mode()) -> ok | {error, term()}.
validate_wt_support(H3Conn, QuicConn, CompatMode) ->
    case quic_h3:get_peer_settings(H3Conn) of
        undefined ->
            {error, settings_not_received};
        PeerSettings ->
            case validate_required_settings(PeerSettings, CompatMode) of
                ok -> validate_transport_params(QuicConn, CompatMode);
                Err -> Err
            end
    end.

%% @doc Check, on the server, the client's SETTINGS and transport
%% parameters (http3-17 §3.1): HTTP/3 datagrams, QUIC datagrams and
%% RESET_STREAM_AT must all be enabled.
-spec validate_client(pid(), map()) -> ok | {error, term()}.
validate_client(H3Conn, PeerSettings) ->
    case peer_setting(PeerSettings, ?H3_SETTING_DATAGRAM) of
        1 -> validate_transport_params(quic_h3:get_quic_conn(H3Conn), latest);
        _ -> {error, h3_datagram_not_enabled}
    end.

%% @doc Pick the draft for a client from its SETTINGS_WT_ENABLED
%% codepoints (http3-17 §7.1): -17 if it sent that one, else -15 if it sent
%% that one, else -17.
-spec select_draft(map()) -> h3_17 | h3_15.
select_draft(PeerSettings) ->
    case {peer_setting(PeerSettings, ?SETTINGS_WT_ENABLED_H3),
          peer_setting(PeerSettings, ?SETTINGS_WT_ENABLED_H3_D15)} of
        {1, _} -> h3_17;
        {_, 1} -> h3_15;
        _ -> h3_17
    end.

validate_transport_params(QuicConn, CompatMode) ->
    case quic:get_peer_transport_params(QuicConn) of
        {ok, TP} ->
            case {maps:get(max_datagram_frame_size, TP, 0),
                  maps:get(reset_stream_at, TP, false), CompatMode} of
                {0, _, _} -> {error, datagrams_not_enabled};
                {_, true, _} -> ok;
                {_, _, latest} -> {error, reset_stream_at_not_enabled};
                %% draft-02 and http3-07 predate RESET_STREAM_AT.
                {_, _, _} -> ok
            end;
        {error, Reason} ->
            {error, {transport_params_unavailable, Reason}}
    end.

validate_required_settings(PeerSettings, CompatMode) ->
    case setting_enabled(PeerSettings, enable_connect_protocol) of
        false -> {error, connect_protocol_not_enabled};
        true -> check_wt_setting(PeerSettings, CompatMode)
    end.

check_wt_setting(PeerSettings, latest) ->
    %% http3-17 §3.1: the server MUST advertise SETTINGS_WT_ENABLED = 1 under
    %% the codepoint of the draft we speak (a value above 1 is an
    %% H3_SETTINGS_ERROR), and HTTP/3 datagrams.
    case {peer_setting(PeerSettings, ?SETTINGS_WT_ENABLED_H3),
          peer_setting(PeerSettings, ?H3_SETTING_DATAGRAM)} of
        {V, _} when is_integer(V), V > 1 -> {error, {settings_error, wt_enabled}};
        {1, 1} -> ok;
        {1, _} -> {error, h3_datagram_not_enabled};
        _ -> {error, wt_not_enabled}
    end;
check_wt_setting(PeerSettings, legacy_browser_compat) ->
    case maps:find(?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02, PeerSettings) of
        {ok, V} when V =/= 0 -> ok;
        _ -> {error, wt_not_enabled}
    end;
check_wt_setting(PeerSettings, draft07) ->
    %% http3-07 §3.1: SETTINGS_WEBTRANSPORT_MAX_SESSIONS above 0 and
    %% HTTP/3 datagrams.
    case {peer_setting(PeerSettings, ?SETTINGS_WT_MAX_SESSIONS_D07),
          peer_setting(PeerSettings, ?H3_SETTING_DATAGRAM)} of
        {N, 1} when is_integer(N), N > 0 -> ok;
        {N, _} when is_integer(N), N > 0 -> {error, h3_datagram_not_enabled};
        _ -> {error, wt_not_enabled}
    end.

%% @doc Tell a draft-02 request from an http3-07 one. Both send
%% `:protocol webtransport'; a draft-02 client may add the
%% `Sec-Webtransport-Http3-Draft02' header, an http3-07 client sends
%% SETTINGS_WEBTRANSPORT_MAX_SESSIONS above 0 and no such header.
-spec legacy_draft(headers(), map()) -> draft02 | draft07.
legacy_draft(Headers, PeerSettings) ->
    case {header_value(<<"sec-webtransport-http3-draft02">>, Headers),
          peer_setting(PeerSettings, ?SETTINGS_WT_MAX_SESSIONS_D07)} of
        {undefined, N} when is_integer(N), N > 0 -> draft07;
        _ -> draft02
    end.

setting_enabled(Settings, Key) ->
    Value = maps:get(Key, Settings, 0),
    Value =:= 1 orelse Value =:= true.

%% Server-side helper: read the incoming CONNECT request and decide which
%% compat mode it is asking for. Returns `{ok, latest | legacy_browser_compat}'
%% on a well-formed request or `{error, Reason}' if the three signals
%% disagree.
%% @doc Determine the compat mode (latest or legacy) from incoming CONNECT headers.
-spec detect_compat_mode(headers()) ->
    {ok, compat_mode()} | {error, term()}.
detect_compat_mode(Headers) ->
    Protocol = header_value(<<":protocol">>, Headers),
    Draft02Marker = header_value(<<"sec-webtransport-http3-draft02">>, Headers),
    case {Protocol, Draft02Marker} of
        {<<"webtransport-h3">>, undefined} ->
            {ok, latest};
        {<<"webtransport-h3">>, _} ->
            %% Sending the draft-02 marker alongside the draft-15 :protocol
            %% is not a valid handshake.
            {error, mixed_draft_signals};
        {<<"webtransport">>, _} ->
            %% draft-02. Some implementations (webtransport-go) do not send
            %% the `Sec-Webtransport-Http3-Draft02' header; treat the
            %% :protocol alone as sufficient evidence of draft-02 intent.
            {ok, legacy_browser_compat};
        {undefined, _} ->
            {error, missing_protocol};
        {_, _} ->
            {error, unknown_protocol}
    end.

header_value(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, Value} -> Value;
        false -> undefined
    end.

%% ============================================================================
%% CONNECT Stream Capsules
%% ============================================================================

%% @doc Encode and send a capsule on the CONNECT stream for the given session.
-spec send_capsule(pid(), non_neg_integer(), wt_h3_capsule:capsule()) -> ok | {error, term()}.
send_capsule(H3Conn, SessionId, Capsule) ->
    quic_h3:send_data(H3Conn, SessionId, wt_h3_capsule:encode(Capsule), false).

%% @doc Send a CLOSE_WEBTRANSPORT_SESSION capsule on the CONNECT stream.
-spec close_session(pid(), non_neg_integer(), non_neg_integer(), binary()) -> ok | {error, term()}.
close_session(H3Conn, SessionId, ErrorCode, Reason) ->
    send_capsule(H3Conn, SessionId, wt_h3_capsule:close_session(ErrorCode, Reason)).

%% @doc Send a DRAIN_WEBTRANSPORT_SESSION capsule to signal graceful shutdown.
-spec drain_session(pid(), non_neg_integer()) -> ok | {error, term()}.
drain_session(H3Conn, SessionId) ->
    send_capsule(H3Conn, SessionId, wt_h3_capsule:drain_session()).

strip_reserved_headers(Headers) ->
    Reserved = #{
        <<":method">> => true,
        <<":protocol">> => true,
        <<":scheme">> => true,
        <<":authority">> => true,
        <<":path">> => true
    },
    [
        {Name, Value}
     || {Name, Value} <- Headers,
        not maps:is_key(Name, Reserved)
    ].

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

request_headers_latest_test() ->
    Headers = request_headers(<<"example.com">>, <<"/wt">>,
                              [{<<"origin">>, <<"https://example.com">>}], latest),
    ?assertEqual({<<":method">>, <<"CONNECT">>}, lists:nth(1, Headers)),
    ?assert(lists:member({<<":protocol">>, <<"webtransport-h3">>}, Headers)),
    ?assertNot(lists:keymember(<<"sec-webtransport-http3-draft02">>, 1, Headers)),
    ?assert(lists:member({<<"origin">>, <<"https://example.com">>}, Headers)).

request_headers_legacy_test() ->
    Headers = request_headers(<<"example.com">>, <<"/wt">>, [], legacy_browser_compat),
    ?assert(lists:member({<<":protocol">>, <<"webtransport">>}, Headers)),
    ?assert(lists:member({<<"sec-webtransport-http3-draft02">>, <<"1">>}, Headers)).

default_settings_latest_disjoint_from_legacy_test() ->
    Latest = default_settings(latest),
    Legacy = default_settings(legacy_browser_compat),
    ?assertEqual(1, maps:get(?SETTINGS_WT_ENABLED_H3, Latest)),
    ?assertNot(maps:is_key(wt_enabled, Latest)),
    ?assertNot(maps:is_key(?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02, Latest)),
    ?assert(maps:is_key(?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02, Legacy)),
    ?assertNot(maps:is_key(?SETTINGS_WT_ENABLED_H3, Legacy)),
    ?assertNot(maps:is_key(?SETTINGS_WT_ENABLED_H3_D15, Legacy)).

%% http3-17 §7.1: the server advertises both draft codepoints, the client
%% only the one it speaks.
wt_enabled_codepoints_test_() ->
    Server = server_settings(latest, #{}),
    Client = client_settings(latest, #{max_data => 10}),
    [
        ?_assertEqual(1, maps:get(16#20b8933b, Server)),
        ?_assertEqual(1, maps:get(16#2c7cf000, Server)),
        ?_assertEqual(1, maps:get(16#20b8933b, Client)),
        ?_assertNot(maps:is_key(16#2c7cf000, Client)),
        ?_assertEqual(10, maps:get(wt_initial_max_data, Client))
    ].

request_headers_draft07_test() ->
    Headers = request_headers(<<"example.com">>, <<"/wt">>, [], draft07),
    ?assert(lists:member({<<":protocol">>, <<"webtransport">>}, Headers)),
    ?assertNot(lists:keymember(<<"sec-webtransport-http3-draft02">>, 1, Headers)).

%% The server's legacy settings carry both legacy drafts; each client only
%% the one it speaks.
legacy_settings_test_() ->
    Server = server_settings(legacy_browser_compat, #{}),
    D02 = client_settings(legacy_browser_compat, #{}),
    D07 = client_settings(draft07, #{}),
    [
        ?_assertEqual(1, maps:get(?SETTINGS_WT_MAX_SESSIONS_D07, Server)),
        ?_assertEqual(1, maps:get(?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02, Server)),
        ?_assertNot(maps:is_key(?SETTINGS_WT_MAX_SESSIONS_D07, D02)),
        ?_assertNot(maps:is_key(?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02, D07)),
        ?_assertEqual(1, maps:get(?SETTINGS_WT_MAX_SESSIONS_D07, D07)),
        ?_assertNot(maps:is_key(?SETTINGS_WT_MAX_SESSIONS_D07, server_settings(latest, #{})))
    ].

legacy_draft_test_() ->
    D07 = #{?SETTINGS_WT_MAX_SESSIONS_D07 => 1},
    Marker = [{<<"sec-webtransport-http3-draft02">>, <<"1">>}],
    [
        ?_assertEqual(draft07, legacy_draft([], D07)),
        ?_assertEqual(draft02, legacy_draft(Marker, D07)),
        ?_assertEqual(draft02, legacy_draft([], #{?SETTINGS_ENABLE_WEBTRANSPORT_DRAFT02 => 1})),
        ?_assertEqual(draft02, legacy_draft([], D07#{?SETTINGS_WT_MAX_SESSIONS_D07 => 0}))
    ].

check_wt_setting_draft07_test_() ->
    [
        ?_assertEqual(ok, check_wt_setting(#{16#c671706a => 4, h3_datagram => 1}, draft07)),
        ?_assertEqual({error, h3_datagram_not_enabled},
                      check_wt_setting(#{16#c671706a => 1}, draft07)),
        ?_assertEqual({error, wt_not_enabled},
                      check_wt_setting(#{16#c671706a => 0, h3_datagram => 1}, draft07))
    ].

select_draft_test_() ->
    [
        ?_assertEqual(h3_17, select_draft(#{16#20b8933b => 1, wt_enabled => 1})),
        ?_assertEqual(h3_15, select_draft(#{16#2c7cf000 => 1})),
        ?_assertEqual(h3_17, select_draft(#{}))
    ].

check_wt_setting_test_() ->
    Ok = #{16#20b8933b => 1, h3_datagram => 1},
    [
        ?_assertEqual(ok, check_wt_setting(Ok, latest)),
        ?_assertEqual({error, {settings_error, wt_enabled}},
                      check_wt_setting(Ok#{16#20b8933b => 2}, latest)),
        ?_assertEqual({error, h3_datagram_not_enabled},
                      check_wt_setting(maps:remove(h3_datagram, Ok), latest)),
        %% A server that only speaks http3-15.
        ?_assertEqual({error, wt_not_enabled},
                      check_wt_setting(#{16#2c7cf000 => 1, h3_datagram => 1}, latest))
    ].

peer_setting_test_() ->
    [
        ?_assertEqual(1, peer_setting(#{16#20b8933b => 1}, 16#20b8933b)),
        ?_assertEqual(1, peer_setting(#{wt_initial_max_data => 1}, 16#2b61)),
        ?_assertEqual(undefined, peer_setting(#{}, 16#20b8933b))
    ].

detect_compat_mode_latest_test() ->
    ?assertEqual({ok, latest},
                 detect_compat_mode([{<<":protocol">>, <<"webtransport-h3">>}])).

detect_compat_mode_legacy_test() ->
    ?assertEqual({ok, legacy_browser_compat},
                 detect_compat_mode([{<<":protocol">>, <<"webtransport">>},
                                     {<<"sec-webtransport-http3-draft02">>, <<"1">>}])).

detect_compat_mode_bare_legacy_test() ->
    %% webtransport-go v0.9 sends `:protocol = webtransport' without the
    %% draft-02 Sec- header; we still recognize it as legacy.
    ?assertEqual({ok, legacy_browser_compat},
                 detect_compat_mode([{<<":protocol">>, <<"webtransport">>}])).

detect_compat_mode_rejects_mixed_test() ->
    ?assertEqual({error, mixed_draft_signals},
                 detect_compat_mode([{<<":protocol">>, <<"webtransport-h3">>},
                                     {<<"sec-webtransport-http3-draft02">>, <<"1">>}])).

response_status_test_() ->
    [
        ?_assertEqual({ok, 200}, response_status([{<<":status">>, <<"200">>}])),
        ?_assert(is_success_response([{<<":status">>, <<"204">>}])),
        ?_assertNot(is_success_response([{<<":status">>, <<"404">>}]))
    ].

-endif.
