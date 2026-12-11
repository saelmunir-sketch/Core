using FluentMigrator;

namespace Resgrid.Providers.MigrationsPg.Migrations
{
    [Migration(439)]
    public class M0439_AbyanDistrictDispatchPg : Migration
    {
        public override void Up()
        {
            Execute.EmbeddedScript("Resgrid.Providers.MigrationsPg.Sql.M0439_AbyanDistrictDispatch.sql");
        }

        public override void Down()
        {
            // Keep the delivery ledger and existing assignments on downgrade.
            // Reapplying the migration must never notify the same call twice.
            Execute.Sql("""
                DROP TRIGGER IF EXISTS abyan_new_call ON calls;
                DROP TRIGGER IF EXISTS abyan_dispatch_transition ON calls;
                DROP TRIGGER IF EXISTS abyan_manual_dispatch ON calldispatchgroups;
                DROP TRIGGER IF EXISTS abyan_manual_recipient ON calldispatches;
                """);
        }
    }
}
