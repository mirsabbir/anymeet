namespace AnyMeet;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        if (args.Length == 2 && args[0] == "--self-test") return SelfTest.Run(args[1]);
        ApplicationConfiguration.Initialize();
        Application.Run(new TrayApp());
        return 0;
    }
}
