export interface VNode {
  tag: string | ((props: any) => VNode);
  props: Record<string, any>;
  children: Array<VNode | string | number>;
}

export const Fragment = "__fragment__";

export function h(
  tag: string | ((props: any) => VNode),
  props: Record<string, any> | null,
  ...children: Array<VNode | string | number>
): VNode {
  return {
    tag,
    props: props ?? {},
    children: children.flat() as Array<VNode | string | number>,
  };
}

export function renderToString(node: VNode | string | number): string {
  if (typeof node === "string" || typeof node === "number") {
    return String(node);
  }
  if (typeof node.tag === "function") {
    return renderToString(node.tag({ ...node.props, children: node.children }));
  }
  const inner = node.children.map(renderToString).join("");
  if (node.tag === Fragment) {
    return inner;
  }
  const attrs = Object.entries(node.props)
    .map(([k, v]) => ` ${k}="${String(v)}"`)
    .join("");
  return `<${node.tag}${attrs}>${inner}</${node.tag}>`;
}

function Badge(props: { label: string; count: number }) {
  return (
    <span class="badge">
      {props.label}:{props.count}
    </span>
  );
}

export function renderCard(title: string, items: string[]): string {
  const tree = (
    <div id="card">
      <h1>{title}</h1>
      <Badge label="items" count={items.length} />
      <ul>
        {items.map((item) => (
          <li>{item}</li>
        ))}
      </ul>
    </div>
  );
  return renderToString(tree);
}
