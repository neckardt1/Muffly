import { networkInterfaces } from "node:os";
import { BlockList, isIPv4 } from "node:net";

export function lanRoute(iface, interfaces = networkInterfaces()) {
  if (!/^en\d+$/.test(iface)) throw Error("Choose an explicit local network interface");
  const privateV4 = new BlockList();
  privateV4.addSubnet("10.0.0.0", 8);
  privateV4.addSubnet("172.16.0.0", 12);
  privateV4.addSubnet("192.168.0.0", 16);
  const a = interfaces[iface]?.find(
    (x) => !x.internal && x.family === "IPv4" && privateV4.check(x.address),
  );
  if (!a?.cidr) throw Error("No private IPv4 address on this interface");
  const subnet = new BlockList();
  const bits = Number(a.cidr.split("/")[1]);
  const net = a.address
    .split(".")
    .map((o, i) => Number(o) & Number(a.netmask.split(".")[i]))
    .join(".");
  subnet.addSubnet(net, bits);
  return {
    iface,
    address: a.address,
    allows(remote) {
      const address = remote?.addr?.split(":")[0];
      return (
        remote?.kind === "ip" &&
        !!address &&
        isIPv4(address) &&
        privateV4.check(address) &&
        subnet.check(address)
      );
    },
  };
}
