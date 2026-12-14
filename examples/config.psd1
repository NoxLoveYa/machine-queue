# Example of ~/.machine-queue/config.psd1: the keys that belong to this user and controller, not to a project.
# Copy it there and edit the copy. A key you do not need can be deleted. docs/config.md lists every key.
@{
    # The machine a command goes to when it names none: the name of a file in machines\ (without .psd1).
    Default = 'builder'

    # The dispatcher is this controller as a machine. Its Wrapper and Node name programs installed on THIS controller, so they
    # are set here and not in the project config. Only Wrapper and Node are read from this file.
    # Dispatcher = @{
    #     # The command prefix of a job that runs on the controller (for example a tool that starts it below normal priority).
    #     Wrapper = @('C:\tools\run-light.exe', '--quiet')
    #     # The Node.js program that runs lib\hidden-run.js when there is no Wrapper.
    #     Node = 'C:\tools\node\node.exe'
    # }
}
