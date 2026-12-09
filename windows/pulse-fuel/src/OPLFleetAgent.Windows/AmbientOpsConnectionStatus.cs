namespace OPLFleetAgent.WindowsApp;

internal enum AmbientOpsConnectionKind
{
    Disabled,
    Discovering,
    Ready,
    NeedsToken,
    Pairing,
    Pushing,
    Live,
    Failed,
}

internal sealed record AmbientOpsConnectionStatus(
    AmbientOpsConnectionKind Kind,
    string Message,
    Uri? Endpoint = null,
    Uri? ApprovalUri = null);
