// nucleic_protocol.h — flat C ABI of NucleicProtocolC.dll (docs/WINDOWS_PORT.md §6).
//
// Contract: every string crossing the boundary is UTF-8 JSON. Strings returned by the DLL are
// owned by the caller and must be released with np_free(). Callbacks fire from one dedicated
// DLL thread; the C# side marshals to its dispatcher.
//
// Status: np_free is implemented; the remaining entry points land with work item 10 and are
// declared here so the P/Invoke surface (windows/NucleicProtocol.Interop) can be written
// against a stable header. Golden CBOR↔JSON fixtures live in fixtures/protocol-abi/.

#ifndef NUCLEIC_PROTOCOL_H
#define NUCLEIC_PROTOCOL_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct np_handle np_handle;
typedef struct np_proj np_proj;

// host_msg_json: one HostMsg, JSON-encoded (wire form is CBOR; the DLL bridges).
typedef void (*np_event_cb)(void* ctx, const char* host_msg_json);
// state_json: connect/disconnect/transport/pairing state changes and errors.
typedef void (*np_state_cb)(void* ctx, const char* state_json);

// config_json: {identityDir, hostKeyPins, ...}
np_handle*  np_client_create(const char* config_json);
void        np_client_set_callbacks(np_handle*, np_event_cb, np_state_cb, void* ctx);
// rendezvous_json: {host, port, psk} — the hostd rendezvous file (docs/WINDOWS_PORT.md §2.4).
int         np_client_connect_local(np_handle*, const char* rendezvous_json);
// endpoint_json: LAN/relay/tailnet endpoint descriptor (remote-cockpit mode, D12).
int         np_client_connect_remote(np_handle*, const char* endpoint_json);
int         np_client_pair(np_handle*, const char* pairing_code);
int         np_client_send_intent(np_handle*, const char* client_msg_json);
void        np_client_close(np_handle*);

// Release any string returned by this library. NULL is accepted.
void        np_free(const char*);

np_proj*    np_projection_create(void);
// Returns an incremental render-diff JSON document; caller frees with np_free.
const char* np_projection_apply(np_proj*, const char* host_msg_json);
void        np_projection_free(np_proj*);

#ifdef __cplusplus
}
#endif

#endif  // NUCLEIC_PROTOCOL_H
