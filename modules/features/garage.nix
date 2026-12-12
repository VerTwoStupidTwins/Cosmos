# modules/features/garage.nix
{
  # LubeLogger, a vehicle maintenance and fuel log (services, repairs, upgrades, fuel mileage, reminders, receipts), at
  # garage.gatica.one over NetBird only. It's behind the Pocket ID gate (oauth2-proxy, cosmos group only) with its own
  # sign-in left off, so whoever gets through is its one admin: LubeLogger's sign-in wants a root user made by hand in
  # its settings and matches OIDC users by email, which the gate makes unnecessary for one person.
  flake.modules.nixos.garage =
    { ... }:
    let
      port = 5000;
    in
    {
      services.lubelogger = {
        enable = true;
        inherit port;
        # Its LiteDB database, documents and photos stay in /var/lib/lubelogger.
        settings = {
          LUBELOGGER_DOMAIN = "https://garage.gatica.one";
          # Receipts and photos.
          LUBELOGGER_ALLOWED_FILE_EXTENSIONS = ".pdf,.png,.jpg,.jpeg,.heic,.webp,.txt";
        };
      };

      topology.self.services.lubelogger = {
        name = "LubeLogger";
        info = "garage.gatica.one";
        details.role.text = "Vehicle maintenance, fuel and reminders.";
      };

      web.sites.garage = {
        inherit port;
        sso = true;
        # A static file: it answers once LubeLogger serves, and skips the sign-in without showing anything.
        healthPath = "/favicon.ico";
        extraConfig = ''
          client_max_body_size 25M;
        '';
        homepage = {
          name = "LubeLogger";
          group = "Home & auto";
          icon = "lubelogger.png";
          description = "Car maintenance and fuel";
          # Vehicles, service records and the next reminder, read locally: its own sign-in is off (above).
          widget = {
            type = "lubelogger";
            url = "http://127.0.0.1:${toString port}";
          };
        };
      };

      monitor = {
        units = [ "lubelogger" ];
        ports.lubelogger = port;
      };
    };
}
