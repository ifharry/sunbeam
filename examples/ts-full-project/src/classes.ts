export class Animal {
  static speciesCount = 0;
  #secretCode: string;

  constructor(
    public name: string,
    protected energy: number,
    readonly tag: string = "animal"
  ) {
    Animal.speciesCount++;
    this.#secretCode = `secret:${name}`;
  }

  get currentEnergy(): number {
    return this.energy;
  }

  set currentEnergy(val: number) {
    if (val < 0) {
      throw new Error("energy cannot be negative");
    }
    this.energy = val;
  }

  revealSecret(): string {
    return this.#secretCode;
  }

  speak(): string {
    return `${this.name} makes a sound`;
  }

  static getSpeciesCount(): number {
    return Animal.speciesCount;
  }
}

export class Dog extends Animal {
  #tricks: string[] = [];

  constructor(name: string, public breed: string) {
    super(name, 100, "dog");
  }

  learn(trick: string): void {
    this.#tricks.push(trick);
  }

  getTricks(): string[] {
    return [...this.#tricks];
  }

  override speak(): string {
    return `${super.speak()} -> Woof (${this.breed})`;
  }
}
