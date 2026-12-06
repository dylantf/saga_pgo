-module(saga_pgo_bridge).

-export([start_pool/1, query/3, begin_tx/1, commit_tx/1, rollback_tx/1, abandon_tx/1, coerce/1, make_null/0, decode_naive_datetime/1, encode_naive_datetime/1, encode_date/1, decode_date/1, encode_time/1, decode_time/1, decode_uuid/1, parse_uuid/1]).

%% Gregorian seconds at the Unix epoch ({{1970,1,1},{0,0,0}}). Used to convert
%% a UTC calendar datetime to/from system-time microseconds.
-define(UNIX_EPOCH_GREGORIAN_SECONDS, 62167219200).

coerce(Value) ->
    Value.

%% NULL parameter — pgo's encoders recognize the atom `null`, not `unit`.
%% Saga's `null ()` calls this so the parameter wire-encodes correctly.
%% Saga's `Unit -> X` lowers to a zero-arity Erlang function.
make_null() ->
    null.

start_pool({sagapgo_Config, PoolName, Host, Port, Database, User, Password, PoolSize, Ssl}) ->
    application:set_env(pg_types, timestamp_config, integer_system_time_microseconds),
    application:set_env(pg_types, uuid_format, string),
    application:ensure_all_started(pgo),
    PoolAtom = binary_to_atom(PoolName, utf8),
    Options = #{
        host => binary_to_list(Host),
        port => Port,
        database => Database,
        user => User,
        password => Password,
        pool_size => PoolSize,
        ssl => Ssl =:= true
    },
    case pgo_pool:start_link(PoolAtom, Options) of
        {ok, _Pid} ->
            {sagapgo_Connection, PoolAtom};
        {error, Reason} ->
            erlang:error({pgo_start_failed, Reason})
    end.

query({sagapgo_Connection, Pool}, Sql, Params) ->
    Options = #{pool => Pool},
    case pgo:query(Sql, Params, Options) of
        #{rows := Rows, num_rows := NumRows} ->
            {ok, {sagapgo_Returned, NumRows, Rows}};
        {error, badarg} ->
            %% pgo's bind-message encoder caught a badarg and stripped the
            %% stacktrace before returning. We can't recover the original frame,
            %% but we can summarize the first few param shapes so you can spot
            %% which slot has a wire-incompatible value.
            ParamCount = length(Params),
            %% Detect row width from the first VALUES (...) group in the SQL,
            %% so we show just one row's worth of params instead of all 10000.
            RowWidth =
                case row_width_from_sql(Sql) of
                    0 -> min(ParamCount, 12);
                    N -> N
                end,
            Sample = lists:sublist(Params, 1, RowWidth),
            io:format(standard_error,
                "[saga_pgo] badarg from pgo encoder~n"
                "  sql:        ~ts~n"
                "  num params: ~p~n"
                "  row width:  ~p (detected from first VALUES group)~n"
                "  first row (look for the odd one out):~n",
                [Sql, ParamCount, RowWidth]),
            lists:foreach(
                fun({I, P}) ->
                    io:format(standard_error, "    [~p] ~ts: ~p~n",
                        [I, classify(P), P])
                end,
                lists:zip(lists:seq(1, length(Sample)), Sample)),
            {error, convert_error(badarg)};
        {error, Error} ->
            {error, convert_error(Error)}
    end.

%% Detect the row width of an INSERT ... VALUES (...) ... query by counting
%% $N placeholders inside the first parenthesized group after a `values`
%% keyword. Returns 0 if no VALUES clause is found, in which case the caller
%% falls back to a fixed cap. Case-insensitive on the keyword.
row_width_from_sql(Sql) when is_binary(Sql) ->
    case find_values(Sql) of
        nomatch -> 0;
        {ok, AfterValues} ->
            case skip_to_paren(AfterValues) of
                nomatch -> 0;
                {ok, Inside} -> count_dollars_until_close(Inside, 0)
            end
    end.

find_values(<<"values", Rest/binary>>) -> {ok, Rest};
find_values(<<"VALUES", Rest/binary>>) -> {ok, Rest};
find_values(<<"Values", Rest/binary>>) -> {ok, Rest};
find_values(<<_, Rest/binary>>) -> find_values(Rest);
find_values(<<>>) -> nomatch.

skip_to_paren(<<$(, Rest/binary>>) -> {ok, Rest};
skip_to_paren(<<_, Rest/binary>>) -> skip_to_paren(Rest);
skip_to_paren(<<>>) -> nomatch.

count_dollars_until_close(<<$), _/binary>>, Acc) -> Acc;
count_dollars_until_close(<<$$, Rest/binary>>, Acc) ->
    %% Skip the digits of $N to avoid double-counting on $123 etc.
    {_, AfterDigits} = skip_digits(Rest),
    count_dollars_until_close(AfterDigits, Acc + 1);
count_dollars_until_close(<<_, Rest/binary>>, Acc) ->
    count_dollars_until_close(Rest, Acc);
count_dollars_until_close(<<>>, Acc) -> Acc.

skip_digits(<<C, Rest/binary>>) when C >= $0, C =< $9 ->
    skip_digits(Rest);
skip_digits(B) -> {ok, B}.

%% Transaction lifecycle primitives. We can't pass a saga effectful callback to
%% pgo:transaction (it compiles to a CPS closure that Erlang can't invoke), so
%% we expose begin/commit/rollback separately and let saga drive the lifecycle.
%%
%% begin_tx checks out a connection, runs BEGIN, and stores the connection in
%% pgo_transaction_connection so subsequent pgo:query calls (from query/3 above)
%% automatically use it. The {Ref, Conn} pair is wrapped in a TxHandle so saga
%% can pass it back to commit_tx / rollback_tx.
begin_tx({sagapgo_Connection, Pool}) ->
    case get(pgo_transaction_connection) of
        undefined ->
            try
                case pgo:checkout(Pool, []) of
                    {ok, Ref, Conn} ->
                        case pgo_handler:extended_query(Conn, "BEGIN", [], #{queue_time => undefined}) of
                            #{command := 'begin'} ->
                                put(pgo_transaction_connection, Conn),
                                {ok, {sagapgo_TxHandle, {Ref, Conn}}};
                            Other ->
                                pgo:checkin(Ref, Conn),
                                {error, {sagapgo_PostgresqlError,
                                         <<"begin failed">>,
                                         <<"unknown">>,
                                         format_term(Other)}}
                        end;
                    {error, CheckoutErr} ->
                        {error, convert_error(CheckoutErr)}
                end
            catch
                Type:Reason ->
                    {error, {sagapgo_PostgresqlError,
                             atom_to_binary(Type, utf8),
                             <<"caught">>,
                             format_term(Reason)}}
            end;
        _ ->
            {error, {sagapgo_NestedTransaction}}
    end.

%% commit_tx and rollback_tx are total — they swallow any cleanup-time errors
%% so the saga handler arm can rely on them returning Unit. The connection is
%% always returned to the pool and the process dict entry is always cleared,
%% even if the COMMIT/ROLLBACK statement itself fails.
commit_tx({sagapgo_TxHandle, {Ref, Conn}}) ->
    catch pgo_handler:extended_query(Conn, "COMMIT", [], #{queue_time => undefined}),
    catch pgo:checkin(Ref, Conn),
    erase(pgo_transaction_connection),
    unit.

rollback_tx({sagapgo_TxHandle, {Ref, Conn}}) ->
    catch pgo_handler:extended_query(Conn, "ROLLBACK", [], #{queue_time => undefined}),
    catch pgo:checkin(Ref, Conn),
    erase(pgo_transaction_connection),
    unit.

%% abandon_tx rolls back a transaction that is still open: the body was left
%% (an abort or a panic) before commit_tx or rollback_tx ran. Those clear the
%% process dict entry, so once the transaction has ended this does nothing.
abandon_tx({sagapgo_TxHandle, {_Ref, Conn}} = Handle) ->
    case get(pgo_transaction_connection) of
        Conn -> rollback_tx(Handle);
        _ -> unit
    end.

format_term(T) ->
    list_to_binary(io_lib:format("~p", [T])).

convert_error(none_available) ->
    {sagapgo_ConnectionUnavailable};
convert_error({pgo_protocol, {parameters, Expected, Got}}) ->
    {sagapgo_UnexpectedArgumentCount, Expected, Got};
convert_error({pgsql_error, #{
    message := Message,
    constraint := Constraint,
    detail := Detail
}}) ->
    {sagapgo_ConstraintViolated, Message, Constraint, Detail};
convert_error({pgsql_error, #{code := Code, message := Message}}) ->
    {sagapgo_PostgresqlError, Code, <<"unknown">>, Message};
convert_error(#{
    error := badarg_encoding,
    type_info := #{name := Expected},
    value := Value
}) ->
    Got = list_to_binary(io_lib:format("~p", [Value])),
    {sagapgo_UnexpectedArgumentType, Expected, Got};
convert_error(closed) ->
    {sagapgo_QueryTimeout};
convert_error(Other) ->
    {sagapgo_PostgresqlError, <<"unknown">>, <<"unknown">>, list_to_binary(io_lib:format("~p", [Other]))}.

%% Postgres TIMESTAMP / TIMESTAMPTZ decoder.
%%
%% Two shapes are accepted because the underlying pg_types library handles
%% the two postgres types differently:
%%
%%   - TIMESTAMP (oid 1114) honors `application:get_env(pg_types, timestamp_config)`,
%%     which we set to `integer_system_time_microseconds` in start_pool. With
%%     that config, values arrive as int64 microseconds since the Unix epoch.
%%
%%   - TIMESTAMPTZ (oid 1184) is hardcoded in pg_timestampz.erl to always
%%     decode with config `[]`, ignoring the env setting entirely. Values
%%     always arrive as `{{Y,M,D},{H,M,S}}` tuples where the seconds field
%%     is integer if microseconds == 0, otherwise float.
decode_naive_datetime(Microseconds) when is_integer(Microseconds) ->
    Seconds = Microseconds div 1000000,
    Us = Microseconds rem 1000000,
    {{Y, Mo, D}, {H, Mi, S}} = calendar:system_time_to_universal_time(Seconds, second),
    {ok, {std_datetime_NaiveDateTime, Y, Mo, D, H, Mi, S, Us}};
decode_naive_datetime({{Y, Mo, D}, {H, Mi, S}}) when is_integer(S) ->
    {ok, {std_datetime_NaiveDateTime, Y, Mo, D, H, Mi, S, 0}};
decode_naive_datetime({{Y, Mo, D}, {H, Mi, S}}) when is_float(S) ->
    IntS = trunc(S),
    Us = trunc((S - IntS) * 1000000),
    {ok, {std_datetime_NaiveDateTime, Y, Mo, D, H, Mi, IntS, Us}};
decode_naive_datetime(Other) ->
    Found = classify(Other),
    {error, {std_dynamic_DecodeError, <<"NaiveDateTime">>, Found, []}}.

%% Postgres TIMESTAMP / TIMESTAMPTZ encoder. A saga NaiveDateTime is documented
%% as UTC, so we compute exact system-time microseconds since the Unix epoch and
%% hand pgo the integer. pg_timestamp's integer clause accepts system-time micros
%% and shifts them onto the postgres 2000-01-01 epoch on the wire, so the same
%% value encodes correctly for both TIMESTAMP and TIMESTAMPTZ. Using an integer
%% (rather than float seconds) keeps sub-second precision exact.
encode_naive_datetime({std_datetime_NaiveDateTime, Y, Mo, D, H, Mi, S, Us}) ->
    Secs = calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, S}})
        - ?UNIX_EPOCH_GREGORIAN_SECONDS,
    Secs * 1000000 + Us.

%% Postgres DATE encoder. pg_date expects a plain {Year, Month, Day} 3-tuple
%% (see deps/pg_types/src/pg_date.erl), but a saga `Std.DateTime.Date` lowers
%% to the tagged 4-tuple {std_datetime_Date, Y, M, D}. Strip the tag.
encode_date({std_datetime_Date, Y, M, D}) ->
    {Y, M, D}.

%% Postgres DATE decoder. pg_date decodes to a plain {Year, Month, Day} 3-tuple
%% (calendar:gregorian_days_to_date) — the inverse of encode_date/1's output.
%% Re-tag it as a saga Std.DateTime.Date.
decode_date({Y, Mo, D}) when is_integer(Y), is_integer(Mo), is_integer(D) ->
    {ok, {std_datetime_Date, Y, Mo, D}};
decode_date(Other) ->
    {error, {std_dynamic_DecodeError, <<"Date">>, classify(Other), []}}.

%% Postgres TIME encoder. pg_date's sibling pg_time expects a {Hours, Minutes,
%% Seconds} 3-tuple where Seconds is an integer for whole seconds or a float for
%% sub-second precision. A saga Time lowers to the tagged 5-tuple
%% {std_datetime_Time, H, Mi, S, Micro}; fold the microseconds into the seconds
%% field, staying integer when there are none so whole seconds stay exact.
%% pg_time rounds the float back to integer micros, so the round-trip is exact.
encode_time({std_datetime_Time, H, Mi, S, 0}) ->
    {H, Mi, S};
encode_time({std_datetime_Time, H, Mi, S, Us}) ->
    {H, Mi, S + Us / 1000000}.

%% Postgres TIME decoder. pg_time gives {Hours, Minutes, Seconds} where Seconds
%% is integer when there are no microseconds, otherwise float — the same shape
%% the TIMESTAMPTZ tuple uses. Split the float back into whole seconds + micros.
decode_time({H, Mi, S}) when is_integer(H), is_integer(Mi), is_integer(S) ->
    {ok, {std_datetime_Time, H, Mi, S, 0}};
decode_time({H, Mi, S}) when is_integer(H), is_integer(Mi), is_float(S) ->
    IntS = trunc(S),
    Us = trunc((S - IntS) * 1000000),
    {ok, {std_datetime_Time, H, Mi, IntS, Us}};
decode_time(Other) ->
    {error, {std_dynamic_DecodeError, <<"Time">>, classify(Other), []}}.

classify(V) when is_binary(V) -> <<"String">>;
classify(V) when is_integer(V) -> <<"Int">>;
classify(V) when is_float(V) -> <<"Float">>;
classify(V) when is_atom(V) -> <<"Atom">>;
classify(V) when is_list(V) -> <<"List">>;
classify(V) when is_tuple(V) -> <<"Tuple">>;
classify(V) when is_map(V) -> <<"Map">>;
classify(_) -> <<"Unknown">>.

%% Postgres UUID decoder. With uuid_format=string set, pgo gives us a 36-byte
%% binary in canonical form (lowercase hex with hyphens). We trust postgres'
%% stored value and just wrap it.
decode_uuid(V) when is_binary(V), byte_size(V) =:= 36 ->
    {ok, {sagapgo_types_Uuid, V}};
decode_uuid(V) when is_binary(V) ->
    {error, {std_dynamic_DecodeError, <<"Uuid">>, <<"String of wrong length">>, []}};
decode_uuid(Other) ->
    {error, {std_dynamic_DecodeError, <<"Uuid">>, classify(Other), []}}.

%% Validate a user-supplied UUID string. Accepts canonical hyphenated form.
parse_uuid(<<A:8/binary, "-", B:4/binary, "-", C:4/binary, "-", D:4/binary, "-", E:12/binary>>) ->
    case all_hex(A) andalso all_hex(B) andalso all_hex(C) andalso all_hex(D) andalso all_hex(E) of
        true -> {ok, {sagapgo_types_Uuid, <<A/binary, "-", B/binary, "-", C/binary, "-", D/binary, "-", E/binary>>}};
        false -> {error, <<"invalid UUID: non-hex character">>}
    end;
parse_uuid(_) ->
    {error, <<"invalid UUID: expected 36-char hyphenated form">>}.

all_hex(<<>>) -> true;
all_hex(<<C, Rest/binary>>) when C >= $0, C =< $9 -> all_hex(Rest);
all_hex(<<C, Rest/binary>>) when C >= $a, C =< $f -> all_hex(Rest);
all_hex(<<C, Rest/binary>>) when C >= $A, C =< $F -> all_hex(Rest);
all_hex(_) -> false.
