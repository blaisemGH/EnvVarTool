class EnvironmentVariableResult {
    [string]$Name
    [EnvironmentVariableScope]$Scope
    [bool]$Changed
    [string]$Backend

    hidden [string]$Value
    hidden [string]$PreviousValue
    hidden [bool]$PathVariable
    hidden [PathAction]$PathAction
    hidden [bool]$SessionUpdated
    hidden [string[]]$AddedSegments
    hidden [string[]]$RemovedSegments
}
